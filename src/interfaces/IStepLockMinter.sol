// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IStepLockMinter
/// @notice The minimal view surface `StepLockGate` (story 037) reads from the lockable batch minter
///         (`BatchNFTMinterNudgeDiscountLockable`, story 036).
interface IStepLockMinter {
    /// @notice Uncapped whole METERED discount steps, `floor(netUSD(min(metered, pot)) / P0)`,
    ///         including the un-flushed discount-token stream exactly as `batchMint`'s flush and
    ///         credit would add it. Story 038 (audit run 29 H-01): only inflow delivered by the
    ///         `NudgeStreamerV2` linear release is metered, so a direct transfer to the minter can
    ///         never raise this figure (it still funds batches).
    function potSteps() external view returns (uint256);

    /// @notice Gas-safe cap on free NFTs per batch. A lock's reservation must stay below it.
    function maxFreePerBatch() external view returns (uint256);

    /// @notice The NFTMinterV2 index the minter batch-mints (the "step" index, 4 on mainnet).
    function dispatcherIndex() external view returns (uint256);

    /// @notice The gate the minter currently consults (`address(0)` when locking is off).
    ///         Story 039 (audit run 29 M-01 `pns29m1`): a `StepLockGate` lock and `enable()` revert
    ///         `StepLock__NotActiveGate` unless this equals the gate's own address, so a gate the
    ///         minter no longer consults (unset or repointed) refuses to burn NFTs for a reservation
    ///         nobody would enforce. The minter's auto-getter for `IStepLockGate public lockGate`
    ///         ABI-encodes an address, so it satisfies this signature.
    function lockGate() external view returns (address);

    /// @notice Sweep any UNMETERED pot of at least `SWEEP_FLOOR_USDC` (1 USDC raw, story 042) into
    ///         the minter's `NudgeStreamerV2` discount-token stream (story 041, audit run 30 M-01
    ///         `pns30m1`, mitigation 1). Permissionless and non-reverting: it skips with no streamer,
    ///         an unregistered stream, no excess, an unpriceable step, or an excess below the floor.
    ///         Every lock (story 043: the gate's ERC1155 receive hook) calls it before reading the pot. Sub-floor dust left in place never counts
    ///         toward a batch while a streamer is set (story 042: batches size from the metered pot).
    function sweepUnmetered() external;

    /// @notice Uncapped whole steps the next batch would size from (story 042, audit run 32 M-01
    ///         `pns31f2`; replaces story 041's `rawPotSteps`). With a streamer set it is the METERED
    ///         figure and equals `potSteps()`; with no streamer it is the RAW pot (unreserved balance).
    ///         The gate's ADMISSION BACKSTOP: a lock refuses a reservation below it
    ///         (`StepLock__WouldBeLapsed(steps, reserved)`); lapse is never decided from it.
    ///         Story 043 k rule: read inside `authorize` (after the batch's sweep, flush and credit) it
    ///         is exactly the pot the batch sizes `free` from, so the gate burns
    ///         `k = min(batchPotSteps(), reserved, maxFreePerBatch())` for a claim.
    function batchPotSteps() external view returns (uint256);

    /// @notice Whether the minter is paused (OZ `Pausable`). Story 045: while paused no holder can
    ///         claim, so `StepLockGate.clearLock()` refunds instead of forfeiting, and the minter's
    ///         lapse figure (`potSteps()`) is frozen.
    function paused() external view returns (bool);
}
