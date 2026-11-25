// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IStepLockGate} from "../../src/interfaces/IStepLockGate.sol";

interface IBatchMintReentry {
    function batchMint(
        uint256 expectedTotal,
        uint8 quotedBoost,
        address recipient,
        uint256 maxPayment,
        address[] calldata bonusTokens,
        uint256[] calldata bonusMinRewards
    ) external returns (uint256, uint256, uint256);
}

/// @notice Programmable `IStepLockGate` for the lockable minter's gate suite (story 036).
///
///         Models the real gate's shape without its lifecycle: a `holder` gets `holderCap`; with
///         `refuseOthers` everyone else reverts `Locked(holder, holderCap)`; otherwise everyone
///         else gets `defaultCap` (`type(uint256).max` unless set). `refuseAll` reverts for every
///         caller. Every `authorize` writes `authorizeCount`, `lastCaller` and `lastPotSteps` to
///         STORAGE, so a later revert in the batch is observable as a rollback of these writes.
///         `reenter` makes `authorize` call back into `batchMint` on `target`.
contract MockStepLockGate is IStepLockGate {
    error Locked(address holder, uint256 reserved);

    address public holder;
    uint256 public holderCap;
    bool public refuseOthers;
    bool public refuseAll;
    uint256 public defaultCap = type(uint256).max;

    bool public reenter;
    address public target;

    uint256 public authorizeCount;
    address public lastCaller;
    uint256 public lastPotSteps;

    function setHolder(address newHolder, uint256 cap) external {
        holder = newHolder;
        holderCap = cap;
    }

    function setRefuseOthers(bool refuse) external {
        refuseOthers = refuse;
    }

    function setRefuseAll(bool refuse) external {
        refuseAll = refuse;
    }

    function setDefaultCap(uint256 cap) external {
        defaultCap = cap;
    }

    function setReenter(address batch, bool on) external {
        target = batch;
        reenter = on;
    }

    function authorize(address caller, uint256 potSteps) external returns (uint256 cap) {
        authorizeCount++;
        lastCaller = caller;
        lastPotSteps = potSteps;
        if (reenter) {
            IBatchMintReentry(target).batchMint(1, 0, address(this), 0, new address[](0), new uint256[](0));
        }
        bool lockedOut;
        (cap, lockedOut) = _cap(caller);
        if (lockedOut) revert Locked(holder, holderCap);
    }

    function previewCap(address caller, uint256) external view returns (uint256 cap, bool lockedOut) {
        (cap, lockedOut) = _cap(caller);
        if (lockedOut) cap = 0;
    }

    function _cap(address caller) private view returns (uint256 cap, bool lockedOut) {
        if (refuseAll) return (0, true);
        if (holder != address(0) && caller == holder) return (holderCap, false);
        if (holder != address(0) && refuseOthers) return (0, true);
        return (defaultCap, false);
    }
}
