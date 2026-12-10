// SPDX-License-Identifier: BUSL-1.1
// (c) Long Gamma Labs, 2024-2026.
pragma solidity ^0.8.30;


contract ErrorReporter {
    error ArrayLengthMismatch();
    // 0xa24a13a6

    error BalanceInequationError(address, uint256, uint256);
    // 0xec0c4a02

    error BalanceInequationErrorSlace(address, uint256, uint256);
    // 0x99af2336

    error BidAskInequationError();
    // 0x092129c7

    error CooldownDurationNotYetPassed();
    // 0x5fba365d 

    error EmptyDomainName();
    // 0x2f601761 

    error EmptyTokenName();
    // 0xe2592aed 

    error EmptyTokenSymbol();
    // 0x19c7070a 

    error Expired();
    // 0x203d82d8 

    error FeeBpsExceedsMaximum();
    // 0x132df9c5 

    error FlagMustBeCleared();
    // 0x45a6ba93

    error FlashLoanUnavailable();
    // 0x4b634dd9

    error Forbidden();
    // 0xee90c468 

    error InsufficientBalance();
    // 0xf4d678b8 

    error InsufficientFeeForPythUpdate();
    // 0xe4764c6f 

    error InsufficientLiquidityValue();
    // 0x5b635d0b 

    error InsufficientMarketMakerLPShare();
    // 0x28f53493 

    error InsufficientMintedLP();
    // 0x212c18d0 

    error InsufficientTokenAmount();
    // 0x2ec48042 

    error InsufficientUSDValue();
    // 0xd6f69157 

    error InvalidDepositor();
    // 0x9be803a2

    error InvalidFlashLoanCallback();
    // 0x946add9e

    error InvalidFlashLoanToken();
    // 0x3dc3c03d

    error InvalidFloatingPointRepresentation();
    // 0xa25f85b7 

    error InvalidImplementation();
    // 0x68155f9a

    error InvalidLiquidityRange();
    // 0x040efbbf

    error InvalidLob();
    // 0xb9c44f1a 

    error InvalidLobAddress();
    // 0xec09da35 

    error InvalidOracleConfidenceLevel();
    // 0xe6b9bbad 

    error InvalidPriceCheckConfiguration();
    // 0xf08d19b3

    error InvalidSignature();
    // 0x8baa579f 

    error InvalidTokenWeights();
    // 0x4b8072c3 

    error InvalidTrader();
    // 0xfb7595a2 

    error InvalidTransfer();
    // 0x2f352531 

    error InvalidVaultAsset();
    // 0x36769106

    error LobDisabled();
    // 0xa6876da4 

    error MarketMakerLPShareExceedsMaximum();
    // 0x84d3d6cb 

    error MaxLiquidityValueExceeded();
    // 0x9009a2d8 

    error MaxOracleAgeExceedsMaximum();
    // 0x8b7df994

    error MaxLobsReached();
    // 0x403c7746

    error MaxTokensReached();
    // 0x08451c3f

    error MaxVaultsReached();
    // 0x78a21723

    error NativeGasTokenDisabled();
    // 0x60787531 

    error NonPositivePrice();
    // 0x13caeeae 

    error NotImplementedYet();
    // 0xf88c75b4 

    error OracleConfTooHigh();
    // 0x004f2349 

    error OrderAlreadyUsed();
    // 0x88b39043 

    error PartiallyPaused();
    // 0x1fa6172a

    error PriceTooBig();
    // 0x9bec8e38 

    error PriceTooSmall();
    // 0x8460540d 

    error SlashingUnAvailable();
    // 0xd7b45887 

    error TokenDisabled();
    // 0x1931ea85 

    error TokenWeightExceeded();
    // 0x725ad4f5 

    error TransferFailed();
    // 0x90b8ec18 

    error UnknownDEX(uint256);
    // 0x5c675cbf

    error UnknownLob();
    // 0x0b1066eb 

    error UnknownPair(uint8);
    // 0xb60dda8b

    error UnknownToken();
    // 0x8698bf37

    error UnknownTokenId();
    // 0x1c3d342f

    error UnsupportedPair(address, address);
    // 0x3016795c

    error VaultAlreadyExists();
    // 0x04aabf33

    error VaultDisabled();
    // 0xd9b5f204

    error WrongNumber();
    // 0x3546a07e 

    error WrongPriceId();
    // 0xec7c6b7e

    error WrongSetup(address);
    // 0x34b502c7

    error WrongTokenId();
    // 0x749aeece 

    error WrongYieldVaultId();
    // 0x94f2d4b7

    error ZeroAddress();
    // 0xd92e233d 

    error ZeroAmount();
    // 0x1f2a2005 
}
