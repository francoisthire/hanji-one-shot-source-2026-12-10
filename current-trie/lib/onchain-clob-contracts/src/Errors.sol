// SPDX-License-Identifier: BUSL-1.1
// Central Limit Order Book (CLOB) exchange
// (c) Long Gamma Labs, 2023-2025.
pragma solidity ^0.8.30;


contract Errors {
    error AddressIsZero();
    error ChainIsUnstableForTrades();
    error ClaimNotAllowed();
    error ExcessiveSignificantFigures();
    error Expired();
    error Forbidden();
    error InsufficientTokenXBalance();
    error InsufficientTokenYBalance();
    error InvalidCommissionRate();
    error InvalidFloatingPointRepresentation();
    error InvalidMarketMaker();
    error InvalidPriceRange();
    error InvalidTransfer();
    error MarketOnlyAndPostOnlyFlagsConflict();
    error MaxCommissionFailure();
    error NativeETHDisabled();
    error NonceExhaustedFailure();
    error NotATrader();
    error OnlyPrivilegedSenderCanCancelOrders();
    error PointerAlreadyFreed();
    error TransferFailed();
    error WrongOwner();
    error ZeroMaxDelayNotAllowed();
    error ZeroRecoveryTimeNotAllowed();
    error ZeroTokenTransferNotAllowed();
}
