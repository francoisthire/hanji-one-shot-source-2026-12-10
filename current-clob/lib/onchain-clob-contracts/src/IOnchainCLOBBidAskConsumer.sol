// SPDX-License-Identifier: BUSL-1.1
// Central Limit Order Book (CLOB) exchange
// (c) Long Gamma Labs, 2023-2025.
pragma solidity ^0.8.30;


interface IOnchainCLOBBidAskConsumer {
    function clobBidAsk(address clob) external returns (uint24 bid, uint24 ask);
    function setBidAsk(uint24 bid, uint24 ask) external;
}
