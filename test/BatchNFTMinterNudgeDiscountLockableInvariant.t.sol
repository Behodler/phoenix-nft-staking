// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// Story 036: hand-maintained copy of `test/BatchNFTMinterNudgeDiscountInvariant.t.sol`, run against the
// lockable successor with `lockGate` UNSET, proving `lockGate == address(0)` is equivalent to the
// predecessor. Keep it in substance identical to the original; gate behaviour lives in
// `BatchNFTMinterNudgeDiscountLockableGate.t.sol`.
//
// Story 038 additions (the only deliberate divergence from the original): the metered-pot
// invariant `invariant_StreamedPotNeverExceedsPot` (`streamedPotUSDC <= availablePotUSDC()`),
// a third-party 1-wei `collectNudge` settle action, and a sticky check that `buyAndBurn` never
// moves `streamedPotUSDC`. The metered pot is maintained whether or not a gate is set.
//
// Story 041 additions (audit run 30 M-01 `pns30m1`): the entry sweep moves direct top-ups of a step
// or more into the stream, so `overflowBatch` now funds its overflow THROUGH the streamer (a direct
// mint would be swept and never reach the batch it is meant to boost); a permissionless
// `sweepUnmetered` action (the call `StepLockGate.lock` makes); and the invariant
// `invariant_RawMinusMeteredBelowOneStep`: after every batch, raw - metered is worth less than one
// step (as the sweep floor measures it), and after every sweep `rawPotSteps() <= potSteps() + 1`.

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {INFTMinterV2} from "yield-claim-nft/interfaces/INFTMinterV2.sol";

import {BatchNFTMinterNudgeDiscountLockable} from "../src/BatchNFTMinterNudgeDiscountLockable.sol";
import {NudgeStreamerV2} from "../src/NudgeStreamerV2.sol";
import {NudgeDiscountLockableFixture} from "./BatchNFTMinterNudgeDiscountLockable.t.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {MockSkyPSM} from "./mocks/MockSkyPSM.sol";
import {MockSUSDS} from "./mocks/MockSUSDS.sol";
import {MockBurnablePhUSD} from "./mocks/MockBurnablePhUSD.sol";
import {MockUniV2AmmRouter} from "./mocks/MockUniV2Amm.sol";

/// @notice Stateful fuzz driver for `BatchNFTMinterNudgeDiscountLockable`, following the
///         `BudgetInvariantHandler` / `afterInvariant` tripwire pattern of
///         `BatchNFTMinterMultiTokenBudgetInvariant.t.sol`.
///
/// @dev    Fuzzes pot top-ups (direct and streamed), `batchMint` at a previewed — or
///         deliberately stale — `expectedTotal` and `quotedBoost`, under-quoted `maxPayment`,
///         `discountPercent`, the audit-27 cap / boost parameters,
///         `burnPercent`, PSM `tin`, AMM repricing, and partial `buyAndBurn`. Violations are
///         recorded in sticky booleans so a later good call cannot mask an earlier bad one.
contract NudgeDiscountLockableHandler is Test {
    BatchNFTMinterNudgeDiscountLockable public batch;
    NudgeStreamerV2 public streamer;
    MockUSDC public usdc;
    MockERC20 public usds;
    MockBurnablePhUSD public phUSD;
    MockSkyPSM public psm;
    MockSUSDS public sUSDS;
    MockUniV2AmmRouter public router;

    address public owner;
    address public buyer;
    address public caller = address(0xCA11E5);
    address public recipient = address(0x5EC1);
    address public donor = address(0xD0D0);
    address public whale = address(0x3A1E);

    uint256 internal constant DUST = 1e6;

    // ---- ghost state ----
    uint256 public calls;
    uint256 public successfulBatches;
    uint256 public noDiscountReverts;
    uint256 public totalMismatchReverts;
    uint256 public boostNotAvailableReverts;
    uint256 public boostedBatches;
    uint256 public cappedBatches;
    uint256 public buysWithBurn;
    uint256 public rallyCarryForwards;
    uint256 public buys;

    uint256 public owedAdded;
    uint256 public owedPaid;

    bool public refundBoundHeld = true;
    bool public buySplitHeld = true;
    /// @dev audit-27: every successful batch had `1 <= paid`, `free <= cap`, and reserved at
    ///      most the live pot.
    bool public capAndPaidHeld = true;
    /// @dev story 038: `buyAndBurn` spends the reserve only, so it never moves the metered pot.
    bool public buyLeftStreamedPot = true;
    /// @dev story 041: after every batch `_netUSD(raw - metered) < P0` (P0 read before the batch,
    ///      the price the in-batch sweep floor used), and after every `sweepUnmetered` the gate's
    ///      raw and metered step figures differ by at most the one floor-rounding step.
    bool public rawWithinOneStepOfMetered = true;
    uint256 public sweeps;

    constructor(
        BatchNFTMinterNudgeDiscountLockable batch_,
        NudgeStreamerV2 streamer_,
        MockUSDC usdc_,
        MockERC20 usds_,
        MockBurnablePhUSD phUSD_,
        MockSkyPSM psm_,
        MockSUSDS sUSDS_,
        MockUniV2AmmRouter router_,
        address owner_,
        address buyer_
    ) {
        batch = batch_;
        streamer = streamer_;
        usdc = usdc_;
        usds = usds_;
        phUSD = phUSD_;
        psm = psm_;
        sUSDS = sUSDS_;
        router = router_;
        owner = owner_;
        buyer = buyer_;

        vm.prank(caller);
        usds.approve(address(batch), type(uint256).max);
        vm.startPrank(donor);
        usdc.approve(address(streamer), type(uint256).max);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- top-ups

    function topUpDirect(uint256 amount) external {
        calls++;
        amount = bound(amount, 0, 60e6);
        usdc.mint(address(batch), amount);
    }

    function topUpStreamed(uint256 amount, uint256 warpBy) external {
        calls++;
        amount = bound(amount, 1, 120e6);
        warpBy = bound(warpBy, 0, 5 days);
        usdc.mint(donor, amount);
        vm.prank(donor);
        streamer.collectNudge(address(batch), address(usdc), amount);
        vm.warp(block.timestamp + warpBy);
    }

    /// @dev story 038: a third party settles the accrued stream TO the minter with a 1-wei
    ///      `collectNudge`, outside any `batchMint`. The settle must still be metered.
    function thirdPartySettle(uint256 warpBy) external {
        calls++;
        vm.warp(block.timestamp + bound(warpBy, 0, 2 days));
        usdc.mint(whale, 1);
        vm.startPrank(whale);
        usdc.approve(address(streamer), 1);
        streamer.collectNudge(address(batch), address(usdc), 1);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- owner knobs

    function setDiscountPercent(uint256 d) external {
        calls++;
        // audit-27: the legal range is {0} ∪ [MIN_DISCOUNT_PERCENT, 99].
        d = bound(d, 0, 50);
        if (d != 0) d += 49;
        vm.prank(owner);
        batch.setDiscountPercent(uint8(d));
    }

    /// @dev audit-27: the owner's remedy for an overflowing pot — rescue some or all of the
    ///      UNRESERVED pot. Must never touch the reserve (`invariant_ReserveNeverExceedsBalance`).
    function rescueUnreserved(uint256 frac) external {
        calls++;
        uint256 unreserved = batch.availablePotUSDC();
        if (unreserved == 0) return;
        uint256 amount = bound(frac, 1, unreserved);
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), owner, amount);
    }

    function setMaxFreePerBatch(uint256 cap) external {
        calls++;
        vm.prank(owner);
        batch.setMaxFreePerBatch(bound(cap, 1, 60));
    }

    function setOverflowNFTsPerBoostPoint(uint256 perPoint) external {
        calls++;
        vm.prank(owner);
        batch.setOverflowNFTsPerBoostPoint(bound(perPoint, 1, 4));
    }

    function setMaxBoost(uint256 boost) external {
        calls++;
        vm.prank(owner);
        batch.setMaxBoost(uint8(bound(boost, 0, 49)));
    }

    function setBurnPercent(uint256 b) external {
        calls++;
        vm.prank(owner);
        batch.setBurnPercent(uint8(bound(b, 0, 100)));
    }

    function setTin(uint256 tin) external {
        calls++;
        psm.setTin(bound(tin, 0, 0.05e18));
    }

    function reprice(bool rally, uint256 amount) external {
        calls++;
        address[] memory path = new address[](2);
        if (rally) {
            amount = bound(amount, 1e18, 2_000_000e18);
            usds.mint(whale, amount);
            vm.startPrank(whale);
            usds.approve(address(sUSDS), amount);
            uint256 shares = sUSDS.deposit(amount, whale);
            IERC20(address(sUSDS)).approve(address(router), shares);
            path[0] = address(sUSDS);
            path[1] = address(phUSD);
            router.swapExactTokensForTokens(shares, 1, path, whale, block.timestamp);
            vm.stopPrank();
        } else {
            amount = bound(amount, 1e18, 2_000_000e18);
            phUSD.mint(whale, amount);
            vm.startPrank(whale);
            phUSD.approve(address(router), amount);
            path[0] = address(phUSD);
            path[1] = address(sUSDS);
            router.swapExactTokensForTokens(amount, 1, path, whale, block.timestamp);
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------- batch

    function batchMintFuzzed(uint256 staleSeed, uint256 quoteSeed) external {
        calls++;
        _doBatch(staleSeed, quoteSeed);
    }

    /// @dev audit-27 composite: push the pot `1..4` boost points past the cap, batch at the
    ///      live boost, then the owner rescues the unreserved leftover (the documented remedy).
    ///      Guarantees capped and boosted batches are reachable in every run without letting the
    ///      pot grow without bound (which would starve the `NoDiscountAvailable` path).
    ///      Story 041: the overflow is STREAMED in and released in full (two windows), because a
    ///      direct mint would be swept into the stream at batch entry and never boost this batch.
    function overflowBatch(uint256 extra, uint256 quoteSeed) external {
        calls++;
        (, uint256 p0,,) = INFTMinterV2(address(batch.tokenMinter())).configs(batch.dispatcherIndex());
        uint256 n = batch.maxFreePerBatch() + batch.overflowNFTsPerBoostPoint() * bound(extra, 1, 4);
        // +6% covers the fuzzed PSM tin (<= 5%).
        uint256 amount = (n * p0 * 106) / 100 / 1e12 + 1;
        usdc.mint(donor, amount);
        vm.prank(donor);
        streamer.collectNudge(address(batch), address(usdc), amount);
        vm.warp(block.timestamp + 20 days);
        // staleSeed 2: neither stale nor over-quoted; 1: over-quoted (live + 1); 0 (story 041):
        // stale `expectedTotal`. Direct top-ups are now swept into the stream at batch entry, so
        // `batchMintFuzzed` rarely meets a pot big enough to reach `TotalMismatch`; this branch
        // keeps that path covered deterministically.
        // Derived from `quoteSeed / 4`, independent of `_doBatch`'s `maxPayment` mode (`% 4`):
        // 1/6 over-quoted, 1/6 stale, 2/3 clean (the pre-041 clean share).
        uint256 mode = (quoteSeed / 4) % 6;
        _doBatch(mode == 0 ? 1 : (mode == 1 ? 0 : 2), quoteSeed);
        uint256 leftover = batch.availablePotUSDC();
        if (leftover != 0) {
            vm.prank(owner);
            batch.rescueERC20(IERC20(address(usdc)), owner, leftover);
        }
    }

    /// @dev story 041: the permissionless sweep `StepLockGate.lock` performs before its pot reads.
    ///      Afterwards the gate's raw and metered step figures may differ only by floor rounding.
    function sweepUnmetered() external {
        calls++;
        batch.sweepUnmetered();
        sweeps++;
        if (batch.rawPotSteps() > batch.potSteps() + 1) rawWithinOneStepOfMetered = false;
    }

    function _doBatch(uint256 staleSeed, uint256 quoteSeed) internal {
        (, uint256 total,, uint256 paidCost,,,) = batch.previewBatch();
        (, _p0Before,,) = INFTMinterV2(address(batch.tokenMinter())).configs(batch.dispatcherIndex());
        uint8 liveBoost;
        (, liveBoost,, _previewReserve) = batch.previewBoost();
        _potBefore = batch.availablePotUSDC() + streamer.pendingStream(address(batch), address(usdc));
        _reserveBefore = batch.pendingBuyUSDC();

        uint256 expectedTotal = total == 0 ? 1 : total;
        if (staleSeed % 5 == 0) expectedTotal += 1; // deliberately stale
        uint8 quotedBoost = liveBoost;
        if (staleSeed % 7 == 1) quotedBoost = liveBoost + 1; // deliberately above live

        uint256 maxPayment;
        uint256 mode = quoteSeed % 4;
        if (mode == 0) maxPayment = paidCost;
        else if (mode == 1) maxPayment = paidCost + DUST + (quoteSeed % 1000e18);
        else if (mode == 2) maxPayment = paidCost == 0 ? 0 : paidCost - 1; // under-quoted
        else maxPayment = paidCost + 2 * DUST;

        usds.mint(caller, maxPayment);
        uint256 callerUsdsBefore = usds.balanceOf(caller);
        uint256 owedBefore = batch.pendingStakerPhUSD();

        // Bonus tokens and floors from the SAME read, before the prank (story 035).
        address[] memory bonusTokens = batch.getBonusTokens();
        uint256[] memory mins = new uint256[](bonusTokens.length);
        vm.prank(caller);
        try batch.batchMint(expectedTotal, quotedBoost, recipient, maxPayment, bonusTokens, mins) returns (
            uint256 totalPaid, uint256 free, uint256 paid
        ) {
            successfulBatches++;
            if (quotedBoost != 0) boostedBatches++;
            _checkCap(free, paid);
            _checkRawWithinOneStep();
            owedAdded += batch.pendingStakerPhUSD() - owedBefore;
            uint256 spent = callerUsdsBefore - usds.balanceOf(caller);
            uint256 refund = maxPayment - spent;
            if (refund > maxPayment || spent != totalPaid || totalPaid != paidCost) {
                refundBoundHeld = false;
            }
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            if (sel == BatchNFTMinterNudgeDiscountLockable.BatchMint__NoDiscountAvailable.selector) {
                noDiscountReverts++;
            } else if (sel == BatchNFTMinterNudgeDiscountLockable.BatchMint__TotalMismatch.selector) {
                totalMismatchReverts++;
            } else if (sel == BatchNFTMinterNudgeDiscountLockable.BatchMint__BoostNotAvailable.selector) {
                boostNotAvailableReverts++;
            }
        }
    }

    // Pre-batch snapshots, in storage for the legacy code generator's stack limit.
    uint256 internal _p0Before;
    uint256 internal _previewReserve;
    uint256 internal _potBefore;
    uint256 internal _reserveBefore;

    /// @dev story 041: the batch credited every settle and swept at entry, so `streamedPotUSDC` is
    ///      exact here and the un-flushed stream is zero (flushed this block).
    function _checkRawWithinOneStep() internal {
        uint256 raw = batch.availablePotUSDC();
        uint256 metered = batch.streamedPotUSDC();
        if (metered > raw) return; // covered by invariant_StreamedPotNeverExceedsPot
        uint256 gross = (raw - metered) * psm.to18ConversionFactor();
        uint256 net = gross - (gross * psm.tin()) / 1e18;
        if (net >= _p0Before) rawWithinOneStepOfMetered = false;
    }

    function _checkCap(uint256 free, uint256 paid) internal {
        uint256 reserved = batch.pendingBuyUSDC() - _reserveBefore;
        uint256 cap = batch.maxFreePerBatch();
        if (free == cap && reserved < _potBefore) cappedBatches++;
        if (paid == 0 || free > cap || reserved > _potBefore || reserved != _previewReserve) {
            capAndPaidHeld = false;
        }
    }

    // ---------------------------------------------------------------- buy

    function buyPartial(uint256 frac) external {
        calls++;
        uint256 reserve = batch.pendingBuyUSDC();
        if (reserve == 0) return;
        uint256 usdcIn = bound(frac, 1, reserve);
        uint256 owedBefore = batch.pendingStakerPhUSD();
        uint256 stakerBefore = phUSD.balanceOf(batch.nftStaker());
        uint256 supplyBefore = phUSD.totalSupply();
        uint256 heldBefore = phUSD.balanceOf(address(batch));
        uint256 streamedBefore = batch.streamedPotUSDC();

        vm.prank(buyer);
        try batch.buyAndBurn(usdcIn, 1, block.timestamp) returns (uint256 out, uint256 toStaker, uint256 burned) {
            buys++;
            uint256 paidOwed = owedBefore - batch.pendingStakerPhUSD();
            owedPaid += paidOwed;
            if (
                out != toStaker + burned || phUSD.balanceOf(batch.nftStaker()) - stakerBefore != toStaker
                    || supplyBefore - phUSD.totalSupply() != burned || phUSD.balanceOf(address(batch)) != heldBefore
            ) buySplitHeld = false;
            if (batch.streamedPotUSDC() != streamedBefore) buyLeftStreamedPot = false;
            if (burned > 0) buysWithBurn++;
            if (out < owedBefore) rallyCarryForwards++;
        } catch {
            // A buy that rounds to zero phUSD out (dust usdcIn) reverts in the router: fine.
        }
    }
}

/// @notice Invariant suite over `NudgeDiscountLockableHandler`.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 850
contract BatchNFTMinterNudgeDiscountLockableInvariantTest is StdInvariant, NudgeDiscountLockableFixture {
    NudgeDiscountLockableHandler internal handler;
    NudgeStreamerV2 internal streamer;

    function setUp() public override {
        super.setUp();
        streamer = new NudgeStreamerV2(owner);
        vm.startPrank(owner);
        batch.setNudgeStreamer(address(streamer));
        streamer.registerStream(address(batch), address(usdc), 10 days);
        // audit-27: start every run with a live boost (the handler then re-fuzzes the knobs).
        batch.setOverflowNFTsPerBoostPoint(1);
        batch.setMaxBoost(20);
        vm.stopPrank();

        handler = new NudgeDiscountLockableHandler(batch, streamer, usdc, usds, phUSD, psm, sUSDS, router, owner, buyer);

        bytes4[] memory selectors = new bytes4[](15);
        selectors[0] = NudgeDiscountLockableHandler.topUpDirect.selector;
        selectors[1] = NudgeDiscountLockableHandler.topUpStreamed.selector;
        selectors[2] = NudgeDiscountLockableHandler.setDiscountPercent.selector;
        selectors[3] = NudgeDiscountLockableHandler.setBurnPercent.selector;
        selectors[4] = NudgeDiscountLockableHandler.setTin.selector;
        selectors[5] = NudgeDiscountLockableHandler.reprice.selector;
        selectors[6] = NudgeDiscountLockableHandler.batchMintFuzzed.selector;
        selectors[7] = NudgeDiscountLockableHandler.buyPartial.selector;
        selectors[8] = NudgeDiscountLockableHandler.setMaxFreePerBatch.selector;
        selectors[9] = NudgeDiscountLockableHandler.setOverflowNFTsPerBoostPoint.selector;
        selectors[10] = NudgeDiscountLockableHandler.setMaxBoost.selector;
        selectors[11] = NudgeDiscountLockableHandler.rescueUnreserved.selector;
        selectors[12] = NudgeDiscountLockableHandler.overflowBatch.selector;
        selectors[13] = NudgeDiscountLockableHandler.thirdPartySettle.selector;
        selectors[14] = NudgeDiscountLockableHandler.sweepUnmetered.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @dev The user never receives the discount token.
    function invariant_UserNeverReceivesDiscountToken() public view {
        assertEq(usdc.balanceOf(handler.caller()), 0, "caller received USDC");
        assertEq(usdc.balanceOf(handler.recipient()), 0, "recipient received USDC");
    }

    /// @dev The reserve never exceeds the balance.
    function invariant_ReserveNeverExceedsBalance() public view {
        assertLe(batch.pendingBuyUSDC(), usdc.balanceOf(address(batch)), "reserve > USDC balance");
    }

    /// @dev phUSD out == staker + burn exactly, on every buy; no bought phUSD stays behind.
    function invariant_BuySplitExact() public view {
        assertTrue(handler.buySplitHeld(), "a buy's phUSD out != toStaker + burned, or phUSD stayed behind");
    }

    /// @dev Refund <= pulled budget, and totalPaid == paidCost on every successful batch.
    function invariant_RefundBound() public view {
        assertTrue(handler.refundBoundHeld(), "refund exceeded budget, or totalPaid != paidCost");
    }

    /// @dev Owed is conserved: cumulative owed added == cumulative owed paid + carried.
    function invariant_OwedConserved() public view {
        assertEq(handler.owedAdded(), handler.owedPaid() + batch.pendingStakerPhUSD(), "owed not conserved");
    }

    /// @dev audit-27: `paid >= 1`, `free <= cap`, reserve <= live pot and == the preview's reserve.
    function invariant_CapAndPaidFloor() public view {
        assertTrue(handler.capAndPaidHeld(), "paid == 0, free > cap, or reserve exceeded the pot / preview");
    }

    /// @dev Story 038 (audit run 29 H-01): the metered pot never exceeds the live pot, under
    ///      streamed and direct top-ups, third-party settles, batches, rescues and buys.
    function invariant_StreamedPotNeverExceedsPot() public view {
        assertLe(batch.streamedPotUSDC(), batch.availablePotUSDC(), "metered pot > live pot");
    }

    /// @dev Story 038: `buyAndBurn` leaves the metered pot unchanged.
    function invariant_BuyLeavesStreamedPot() public view {
        assertTrue(handler.buyLeftStreamedPot(), "buyAndBurn moved streamedPotUSDC");
    }

    /// @dev Story 041 (audit run 30 M-01 `pns30m1`): with a stream registered, after a batch or a
    ///      lock's sweep the raw pot exceeds the metered pot by less than one step, so no lock can
    ///      be admitted over unmetered steps.
    function invariant_RawMinusMeteredBelowOneStep() public view {
        assertTrue(handler.rawWithinOneStepOfMetered(), "raw - metered >= one step after a batch or sweep");
    }

    function afterInvariant() public view {
        assertGt(handler.calls(), 0, "TRIPWIRE: handler never called");
        assertGt(handler.successfulBatches(), 0, "TRIPWIRE: no batch ever succeeded");
        assertGt(handler.noDiscountReverts(), 0, "TRIPWIRE: NoDiscountAvailable never hit");
        assertGt(handler.totalMismatchReverts(), 0, "TRIPWIRE: TotalMismatch never hit");
        assertGt(handler.boostNotAvailableReverts(), 0, "TRIPWIRE: BoostNotAvailable never hit");
        assertGt(handler.boostedBatches(), 0, "TRIPWIRE: no boosted batch");
        assertGt(handler.cappedBatches(), 0, "TRIPWIRE: no capped batch");
        assertGt(handler.buysWithBurn(), 0, "TRIPWIRE: no buy ever burned");
        assertGt(handler.rallyCarryForwards(), 0, "TRIPWIRE: no rally carry-forward");
        assertGt(handler.sweeps(), 0, "TRIPWIRE: sweepUnmetered never called");
    }
}
