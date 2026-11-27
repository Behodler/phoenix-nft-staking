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
    ///         Story 039 (audit run 29 M-01 `pns29m1`): `StepLockGate.lock()` and `enable()` revert
    ///         `StepLock__NotActiveGate` unless this equals the gate's own address, so a gate the
    ///         minter no longer consults (unset or repointed) refuses to burn NFTs for a reservation
    ///         nobody would enforce. The minter's auto-getter for `IStepLockGate public lockGate`
    ///         ABI-encodes an address, so it satisfies this signature.
    function lockGate() external view returns (address);

    /// @notice Sweep any UNMETERED pot of one step or more into the minter's `NudgeStreamerV2`
    ///         discount-token stream (story 041, audit run 30 M-01 `pns30m1`, mitigation 1).
    ///         Permissionless and non-reverting: it skips with no streamer, an unregistered stream,
    ///         no excess, an unpriceable step, or an excess worth less than one step. `lock()` calls
    ///         it before reading the pot, so after it the raw and metered pots agree to within one
    ///         step.
    function sweepUnmetered() external;

    /// @notice Uncapped whole RAW discount steps: `potSteps()` without the metered `min`, over the
    ///         unswept pot (unreserved balance plus the un-flushed stream). Story 041 mitigation 2:
    ///         the gate's ADMISSION BACKSTOP. `lock()` refuses a reservation below it
    ///         (`StepLock__WouldBeLapsed(raw, reserved)`); lapse is never decided from it.
    function rawPotSteps() external view returns (uint256);
}
