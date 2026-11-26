// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {INudgeStreamer} from "./INudgeStreamer.sol";

/// @title  INudgeStreamerV2
/// @notice `INudgeStreamer` plus a cumulative, never-decreasing settle counter.
/// @dev    `totalStreamed(batchMinter, token)` is the total amount of `token` the
///         streamer has ever transferred to `batchMinter` through its linear
///         release, whoever triggered the settle (`pullPendingStream`, a
///         third-party `collectNudge`, or an owner `registerStream`). A consumer
///         that checkpoints it can meter exactly how much of its balance arrived
///         through the stream, as opposed to a direct transfer.
interface INudgeStreamerV2 is INudgeStreamer {
    function totalStreamed(address batchMinter, address token) external view returns (uint256);
}
