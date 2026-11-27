// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {INudgeStreamer} from "./INudgeStreamer.sol";

/// @title  INudgeStreamerV2
/// @notice `INudgeStreamer` plus a cumulative, never-decreasing settle counter,
///         the per-stream state getter, a per-token restart minimum and two owner
///         rescues (audit run 30 M-01 `pns30m1`, guards (b) and (d)).
/// @dev    `totalStreamed(batchMinter, token)` is the total amount of `token` the
///         streamer has ever transferred to `batchMinter` through its linear
///         release, whoever triggered the settle (`pullPendingStream`, a
///         third-party `collectNudge`, or an owner `registerStream`). A consumer
///         that checkpoints it can meter exactly how much of its balance arrived
///         through the stream, as opposed to a direct transfer.
interface INudgeStreamerV2 is INudgeStreamer {
    function totalStreamed(address batchMinter, address token) external view returns (uint256);

    /// @notice Raw stream state for `(batchMinter, token)`. `duration == 0` means unregistered.
    ///         `rewardPerSecond` is scaled by the streamer's `PRECISION` (1e18).
    function streams(address batchMinter, address token)
        external
        view
        returns (uint256 duration, uint256 buffer, uint256 rewardPerSecond, uint256 lastUpdate);

    /// @notice Per-token deposit size (native units) at or above which `collectNudge`
    ///         restarts the stream window. `0` (default) restarts on every deposit.
    function minRestart(address token) external view returns (uint256);

    function setMinRestart(address token, uint256 amount) external;

    /// @notice True once any stream has been registered for `token`; never cleared.
    ///         Bars `rescueERC20` for that token.
    function hasStream(address token) external view returns (bool);

    /// @notice Owner refund of part of a named stream's undistributed buffer. Never to the owner.
    function rescueFromStream(address batchMinter, address token, address to, uint256 amount) external;

    /// @notice Owner recovery of a token that has never been streamed here. Never to the owner.
    function rescueERC20(IERC20 token, address to, uint256 amount) external;
}
