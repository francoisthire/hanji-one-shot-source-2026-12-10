// SPDX-License-Identifier: BUSL-1.1
// (c) Long Gamma Labs, 2024-2025.
pragma solidity ^0.8.30;


interface IBalancesConsumer {
    function updateTotalAssets(uint8 tokenId, uint256 totalAssets) external;
}
