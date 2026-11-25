// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {MockNFTMinterV2MintFor} from "./MockNFTMinterV2MintFor.sol";

/// @notice `MockNFTMinterV2MintFor` plus `NFTMinterV2`'s burner path (story 037), mirroring the real
///         contract (yield-claim-nft `INFTMinterV2.burn` / `authorizedBurners` /
///         `setAuthorizedBurner`):
///           - `burn(holder, tokenId, quantity)` requires ONLY `authorizedBurners[msg.sender]`;
///           - it checks NO approval from `holder` and NO pause / disabled flag;
///           - it burns `quantity` of `tokenId` from `holder` on the staked ERC1155.
///         Per-index `configs` (dispatcher, price, growth, disabled) come from the inherited
///         `setConfig` / `setDispatcher` / `setDispatcherDisabled`, so indices 1-5 are settable.
///
///         `setBurnCallback(target, data)` makes every `burn` first call `target` with `data` and
///         bubble any revert verbatim: the reentrancy probe for `StepLockGate.lock`.
///         Inherits rather than edits the shared mocks, so existing suites are untouched.
contract MockNFTMinterV2Burnable is MockNFTMinterV2MintFor {
    mapping(address => bool) public authorizedBurners;
    uint256 public burnCallCount;

    address public burnCallbackTarget;
    bytes public burnCallbackData;

    error MockNFTMinterV2Burnable__NotAuthorizedBurner(address caller);

    function setAuthorizedBurner(address burner, bool authorized) external {
        authorizedBurners[burner] = authorized;
    }

    function setBurnCallback(address target, bytes calldata data) external {
        burnCallbackTarget = target;
        burnCallbackData = data;
    }

    function burn(address holder, uint256 tokenId, uint256 quantity) external {
        if (!authorizedBurners[msg.sender]) revert MockNFTMinterV2Burnable__NotAuthorizedBurner(msg.sender);
        burnCallCount += 1;
        address target = burnCallbackTarget;
        if (target != address(0)) {
            (bool ok, bytes memory ret) = target.call(burnCallbackData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        stakedToken.burn(holder, tokenId, quantity);
    }
}
