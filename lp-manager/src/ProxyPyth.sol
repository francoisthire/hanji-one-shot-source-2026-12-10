// SPDX-License-Identifier: BUSL-1.1
// (c) Long Gamma Labs, 2024-2025.
pragma solidity ^0.8.30;


import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";


import { FixedPointMathLib } from "@solmate/src/utils/FixedPointMathLib.sol";


import { IPyth } from "@pythnetwork/pyth-sdk-solidity/IPyth.sol";
import { PythStructs } from "@pythnetwork/pyth-sdk-solidity/PythStructs.sol";


import { ErrorReporter } from "./ErrorReporter.sol";
import { ILPManager } from "./interfaces/ILPManager.sol";
import { TokenValueCalculator } from "./utils/TokenValueCalculator.sol";


contract ProxyPyth {
    using FixedPointMathLib for uint256;
    using SafeCast for uint256;

    IPyth immutable pyth;
    uint24 constant ORACLE_REL_CONF_DIVISOR = 1e7;

    struct EpochPriceData {
        uint64 cMaxPrice;
        uint64 cMinPrice;
        uint64 pMaxPrice;
        uint64 pMinPrice;

        int32 expo;
        uint64 cTime;
        uint64 pTime;
    }

    struct TokenPriceData {
        uint128 price;
        uint128 timestamp;
    }

    mapping (address => mapping(bytes32 => EpochPriceData)) public epochPriceHistory;
    mapping (address => TokenPriceData) public tokenPriceDataByAddress;

    constructor(address _pythAddress) {
        pyth = IPyth(_pythAddress);
    }

    /// @notice Updates and retrieves the epoch price for a given oracle price ID.
    /// @dev This function updates the epoch price data and returns the current price and its exponent.
    ///      If the maximum price is required, cMaxPrice is used; otherwise, cMinPrice is used.
    /// @param oraclePriceId The identifier of the oracle price for which to get the epoch price.
    /// @param maxOracleAge Maximum allowable age (in seconds) for the oracle price before considered stale.
    /// @param oracleConfRel Maximum relative confidence interval (basis points) allowed for price validation.
    /// @param maxPriceRequired A flag indicating whether the maximum price should be used.
    /// @return price The price of the token.
    /// @return priceExpo The exponent of the token price.
    function updateAndGetEpochPrice(
        bytes32 oraclePriceId,
        uint24 maxOracleAge,
        uint24 oracleConfRel,
        bool maxPriceRequired
    ) public returns (uint256 price, int32 priceExpo) {
        // Fetching current pyth price.
        PythStructs.Price memory pythPrice = pyth.getPriceNoOlderThan(oraclePriceId, maxOracleAge);

        require(pythPrice.price > 0, ErrorReporter.NonPositivePrice());
        uint64 currentOraclePrice = uint64(pythPrice.price);

        // Price confidence interval check.
        require(
            uint256(ORACLE_REL_CONF_DIVISOR) * pythPrice.conf <= uint256(oracleConfRel) * currentOraclePrice,
            ErrorReporter.OracleConfTooHigh()
        );

        EpochPriceData memory epochPriceData = epochPriceHistory[msg.sender][oraclePriceId];

        int32 newPriceExpo = pythPrice.expo;
        if (epochPriceData.cTime == 0) { // initial setup
            epochPriceData.expo = newPriceExpo;
        }
        priceExpo = epochPriceData.expo;

        if (priceExpo != newPriceExpo) {
            // Generally, it seems that the exponent will change infrequently and not significantly,
            // so we can limit ourselves to a simple algorithm.

            if (priceExpo > newPriceExpo) {
                uint256 power;
                unchecked {
                    power = uint256(int256(priceExpo - newPriceExpo));
                }
                uint256 factor = 10 ** power;

                epochPriceData.cMinPrice = (epochPriceData.cMinPrice * factor).toUint64();
                epochPriceData.cMaxPrice = (epochPriceData.cMaxPrice * factor).toUint64();
                epochPriceData.pMaxPrice = (epochPriceData.pMaxPrice * factor).toUint64();
                epochPriceData.pMinPrice = (epochPriceData.pMinPrice * factor).toUint64();
            } else {
                uint256 power;
                unchecked {
                    power = uint256(int256(newPriceExpo - priceExpo));
                }
                uint256 factor = 10 ** power;

                // Round down for minimum prices
                epochPriceData.cMinPrice = uint64(epochPriceData.cMinPrice / factor);
                epochPriceData.pMinPrice = uint64(epochPriceData.pMinPrice / factor);
                
                // Round up for maximum prices
                epochPriceData.cMaxPrice = uint64((epochPriceData.cMaxPrice + factor - 1) / factor);
                epochPriceData.pMaxPrice = uint64((epochPriceData.pMaxPrice + factor - 1) / factor);
            }

            priceExpo = newPriceExpo;
            epochPriceData.expo = newPriceExpo;
        }

        // There are two possible cases:
        if (block.timestamp > epochPriceData.cTime + maxOracleAge) {
            // it's time to transfer the old epoch
            epochPriceData.pMaxPrice = epochPriceData.cMaxPrice;
            epochPriceData.pMinPrice = epochPriceData.cMinPrice;
            epochPriceData.pTime = epochPriceData.cTime;

            epochPriceData.cMaxPrice = currentOraclePrice;
            epochPriceData.cMinPrice = currentOraclePrice;
            epochPriceData.cTime = block.timestamp.toUint64();
        } else {
            // we are updating the current epoch
            if (currentOraclePrice > epochPriceData.cMaxPrice) {
                epochPriceData.cMaxPrice = currentOraclePrice;
            } else if (currentOraclePrice < epochPriceData.cMinPrice) {
                epochPriceData.cMinPrice = currentOraclePrice;
            }
        }

        // Selecting proper price.
        bool oldEpochActual = (block.timestamp < epochPriceData.pTime + 2 * maxOracleAge);
        if (maxPriceRequired) {
            price = epochPriceData.cMaxPrice;
            if (oldEpochActual && (epochPriceData.pMaxPrice > price)) {
                price = epochPriceData.pMaxPrice;
            }
        } else {
            price = epochPriceData.cMinPrice;
            if (oldEpochActual && epochPriceData.pMinPrice < price) {
                price = epochPriceData.pMinPrice;
            }
        }

        epochPriceHistory[msg.sender][oraclePriceId] = epochPriceData;
    }

    /// @notice Validates if the current price movement is within the allowed range and resets the price if needed.
    /// @param cPrice The current price to be validated.
    /// @param maxPriceAge The maximum allowed age of the previous price in seconds.
    /// @param baseMultiplier Base multiplier in WAD (1e18) format that defines the minimum allowed price 
    ///        relative to the previous price. For example, 0.95e18 means price cannot drop below 95% of previous price.
    /// @param maxPriceChange The maximum allowed price change per square root of time unit 
    ///        (√seconds). Used in formula: maxPriceDiff = sqrt(timeDelta) * maxPriceChange
    /// @return isOk A boolean indicating whether the current price movement is valid or not.
    function validateAndResetPriceIfNeeded(
        uint256 cPrice,
        uint256 maxPriceAge,
        uint256 baseMultiplier,
        uint256 maxPriceChange
    ) external returns (bool isOk) {
        uint256 pPrice = tokenPriceDataByAddress[msg.sender].price;
        uint256 pTimestamp = tokenPriceDataByAddress[msg.sender].timestamp;

        if (cPrice >= pPrice) {
            isOk = true;
        } else {
            uint256 timeDelta = block.timestamp - pTimestamp;
            uint256 maxPriceDiff = Math.sqrt(timeDelta) * maxPriceChange;

            uint256 lowestValidPrice;
            if (baseMultiplier > maxPriceDiff) {
                lowestValidPrice = pPrice.mulWadDown(baseMultiplier - maxPriceDiff);
            }

            isOk = (cPrice >= lowestValidPrice);
            
            if (isOk && timeDelta <= maxPriceAge) {
                return true;
            }
        }

        resetPrice(cPrice);
    }

    /// @notice Resets the price of the token.
    /// @param cPrice The current price of the token.
    function resetPrice(uint256 cPrice) public {
        tokenPriceDataByAddress[msg.sender].price = cPrice.toUint128();
        tokenPriceDataByAddress[msg.sender].timestamp = block.timestamp.toUint128();
    }

    /// @dev Retrieves the reserves and their USD value for a given token.
    /// @param tokenId The identifier of the token for which to retrieve the reserves.
    /// @param maxOracleAge Maximum allowable age of oracle price data in seconds.
    /// @param isAdding Flag indicating if tokens are being added (true) or removed (false).
    /// @return totalUSDValue The total USD value of all tokens in the contract.
    /// @return initialTokenUSDValue The USD value of the specified token (tokenId).
    /// @return tokenPrice The price of the specified token (tokenId).
    /// @return tokenPriceExpo The price exponent of the specified token (tokenId).
    function getReserves(
        uint8 tokenId,
        uint16 maxOracleAge,
        bool isAdding
    ) external returns (
        uint256 totalUSDValue,
        uint256 initialTokenUSDValue,
        uint256 tokenPrice,
        int32 tokenPriceExpo
    ) {
        address lpManagerAddress = msg.sender;

        ILPManager lpManager = ILPManager(lpManagerAddress);

        uint256 nTokens = lpManager.getTokensCount();
        for (uint8 i = 0; i < nTokens; ++i) {
            (
                ,
                ,
                ,
                ,
                ,
                uint8 decimals,
                uint24 oracleConfRel,
                bytes32 oraclePriceId
            ) = lpManager.tokens(i);

            (uint256 balance, uint256 orderAmount, uint256 depositAmount) = lpManager.getTokenAllocation(i);
            uint256 currentTokenShares = balance + orderAmount + depositAmount;

            (uint256 currentTokenPrice, int32 currentTokenPriceExpo) = updateAndGetEpochPrice(
                oraclePriceId,
                maxOracleAge,
                oracleConfRel,
                isAdding != (i == tokenId)
                // This flag indicates whether to take the maximum oracle price.
                // If we are adding tokens, then all tokens, except for the one being added,
                // should be counted at the maximum price, and the added one - at the minimum.
                // If we are removing tokens, then the opposite applies.
            );

            uint256 currentTokenValue = TokenValueCalculator.calcNormalizedValue(
                currentTokenShares,
                decimals,
                currentTokenPrice,
                currentTokenPriceExpo
            );
            totalUSDValue += currentTokenValue;

            if (i == tokenId) {
                initialTokenUSDValue = currentTokenValue;
                tokenPrice = currentTokenPrice;
                tokenPriceExpo = currentTokenPriceExpo;
            }
        }
    }
}
