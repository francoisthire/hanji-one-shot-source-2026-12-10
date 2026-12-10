// SPDX-License-Identifier: BUSL-1.1
// Central Limit Order Book (CLOB) exchange
// (c) Long Gamma Labs, 2023-2025.
pragma solidity ^0.8.30;


interface IWatchDog {
   function touch() external;
   function isChainStable() external view returns (bool);
}
