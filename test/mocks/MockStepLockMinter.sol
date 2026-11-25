// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Settable stand-in for the lockable minter's view surface the `StepLockGate` reads
///         (`potSteps`, `maxFreePerBatch`, `dispatcherIndex`) — story 037 unit tests. Tests prank
///         as this contract's address to call the gate's `onlyMinter` `authorize`.
contract MockStepLockMinter {
    uint256 public potSteps;
    uint256 public maxFreePerBatch;
    uint256 public dispatcherIndex;

    constructor(uint256 maxFree, uint256 index) {
        maxFreePerBatch = maxFree;
        dispatcherIndex = index;
    }

    function setPotSteps(uint256 steps) external {
        potSteps = steps;
    }

    function setMaxFreePerBatch(uint256 cap) external {
        maxFreePerBatch = cap;
    }

    function setDispatcherIndex(uint256 index) external {
        dispatcherIndex = index;
    }
}
