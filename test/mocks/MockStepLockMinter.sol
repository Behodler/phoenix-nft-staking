// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Settable stand-in for the lockable minter's view surface the `StepLockGate` reads
///         (`potSteps`, `maxFreePerBatch`, `dispatcherIndex`, `lockGate`) — story 037 unit tests
///         (`lockGate` added in story 039; tests wire it with `setLockGate`). Tests prank
///         as this contract's address to call the gate's `onlyMinter` `authorize`.
///         Story 041: `sweepUnmetered` is a no-op that counts its calls (`sweepCalls`), and
///         `rawPotSteps` returns a settable value (default 0, so the backstop is inert unless set).
contract MockStepLockMinter {
    uint256 public potSteps;
    uint256 public rawPotSteps;
    uint256 public sweepCalls;
    uint256 public maxFreePerBatch;
    uint256 public dispatcherIndex;
    address public lockGate;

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

    function setLockGate(address gate) external {
        lockGate = gate;
    }

    function setRawPotSteps(uint256 steps) external {
        rawPotSteps = steps;
    }

    function sweepUnmetered() external {
        ++sweepCalls;
    }
}
