// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IStepLockGate
/// @notice The lock gate `BatchNFTMinterNudgeDiscountLockable` consults inside `batchMint` (story 036).
///         A gate lets one address reserve upcoming discount steps; the minter asks it, once per
///         batch, whether the caller may mint and how many free NFTs they may take.
/// @dev    Design source: phase-2-staging `docs/NudgeLock/step-lock-plan.md` §3.1 / §3.2. A "step"
///         is one free NFT's worth of pot; `potSteps = floor(potUSD / P0)`, computed with the
///         minter's own PSM maths and NOT capped by `maxFreePerBatch`.
interface IStepLockGate {
    /// @notice Called by the minter inside `batchMint`, after the stream flush and the pot read,
    ///         before any value moves, with the same `potSteps` the batch uses.
    /// @dev    Reverts (e.g. `Locked(holder, reserved)`) to refuse `caller`. Returns the free-NFT
    ///         cap: `type(uint256).max` when there is no live lock, `reserved` for the live lock's
    ///         holder (and ends the lock). A batch that reverts later rolls this call back too.
    /// @param  caller   The `msg.sender` of `batchMint` (helper contracts are not recognised).
    /// @param  potSteps Uncapped whole steps in the pot after the flush.
    /// @return cap      Upper bound on the batch's free NFTs.
    function authorize(address caller, uint256 potSteps) external returns (uint256 cap);

    /// @notice View twin of `authorize` for previews.
    /// @return cap       The cap `authorize` would return for `caller` at `potSteps`.
    /// @return lockedOut True when `authorize` would refuse `caller`.
    function previewCap(address caller, uint256 potSteps) external view returns (uint256 cap, bool lockedOut);
}
