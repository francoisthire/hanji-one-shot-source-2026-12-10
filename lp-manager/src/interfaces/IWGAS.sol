// SPDX-License-Identifier: BUSL-1.1
// (c) Long Gamma Labs, 2024-2025.
pragma solidity ^0.8.30;


interface IWGAS {
    function deposit() external payable;
    function withdraw(uint wad) external;
}
