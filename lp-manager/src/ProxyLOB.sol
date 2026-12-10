// SPDX-License-Identifier: BUSL-1.1
// (c) Long Gamma Labs, 2024-2025.
pragma solidity ^0.8.30;


import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { ReentrancyGuardTransientUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardTransientUpgradeable.sol";


import { IPyth } from "@pythnetwork/pyth-sdk-solidity/IPyth.sol";
import { FixedPointMathLib } from "@solmate/src/utils/FixedPointMathLib.sol";


import { IOnchainCLOB } from "@onchainclob/contracts/IOnchainCLOB.sol";
import { ITrie } from "@onchainclob/contracts/ITrie.sol";


import { IProxyLOB } from "./interfaces/IProxyLOB.sol";
import { ErrorReporter } from "./ErrorReporter.sol";
import { PythPriceHelper } from "./utils/PythPriceHelper.sol";


abstract contract ProxyLOB is IProxyLOB, PausableUpgradeable, ReentrancyGuardTransientUpgradeable {
    using FixedPointMathLib for uint256;

    uint8 constant nonceLength = 39;
    uint16 constant BASIS_POINTS_DIVISOR = 1e4;

    mapping (uint8 => uint256) lobReservesByTokenId;
    IPyth immutable pyth;

    function placeOrder(
        uint8 lobId,
        bool isAsk,
        uint128 quantity,
        uint72 price,
        uint128 maxCommission,
        bool marketOnly,
        bool postOnly,
        uint256 expires,
        bytes[] calldata priceUpdateData
    ) external nonReentrant payable returns (uint64 orderId) {
        _checkTrader(msg.sender);
        _checkLOB(lobId);
        PythPriceHelper.updatePrices(pyth, priceUpdateData);

        (orderId,,,) = _placeOrder(
            lobId,
            isAsk,
            quantity,
            price,
            maxCommission,
            marketOnly,
            postOnly,
            expires
        );
    }

    function claimOrder(
        uint8 lobId,
        uint64 orderId,
        bool onlyClaim,
        uint256 expires
    ) external nonReentrant {
        _checkLOB(lobId);

        if (!onlyClaim) {
            _checkTrader(msg.sender);
        }

        _claimOrder(lobId, orderId, onlyClaim, expires);
    }

    function _checkTrader(address) virtual internal;
    function _checkLOB(uint8) virtual internal;
    function ensureNotPartiallyPaused() virtual public view;
    function _getLobById(uint8) virtual internal returns (
        address lobAddress,
        uint8 tokenIdX,
        uint8 tokenIdY,
        uint16 maxOrderDistanceBps
    );
    function _getTokenDecimalsById(uint8) virtual internal returns (uint8);
    function getPriceOf(uint8 tokenId) virtual public view returns (uint256, int32);
    function _validateLPPriceAndDistributeFees() virtual internal;
    function _sync(uint8 tokenId) virtual internal;

    function _placeOrder(
        uint8 lobId,
        bool isAsk,
        uint128 quantity,
        uint72 price,
        uint128 maxCommission,
        bool marketOnly,
        bool postOnly,
        uint256 expires
    )
        internal
        returns (uint64 orderId, uint128 executedShares, uint128 executedValue, uint128 aggressiveFee)
    {
        _requireNotPaused();
        ensureNotPartiallyPaused();

        (address lobAddress, uint8 tokenIdX, uint8 tokenIdY, uint16 maxOrderDistanceBps) = _getLobById(lobId);
        IOnchainCLOB lob = IOnchainCLOB(payable(lobAddress));

        (uint256 scalingFactorTokenX, uint256 scalingFactorTokenY,,,,,,,,, uint64 passiveCommissionRate,,) = lob.getConfig();

        bool shouldControlPrices = maxOrderDistanceBps != type(uint16).max;
        // Special case: uint16.max (65535) disables price control checks

        if (shouldControlPrices) {
            uint8 scalingFactorTokenXExpo = _log10(scalingFactorTokenX);
            uint8 scalingFactorTokenYExpo = _log10(scalingFactorTokenY);

            (uint256 priceX, int32 expoX) = getPriceOf(tokenIdX);
            (uint256 priceY, int32 expoY) = getPriceOf(tokenIdY);

            int256 decimalAdjustment;
            unchecked {
                // Safe to use unchecked as the maximum possible value fits within int256 range
                // Max value: ~2^32 + 255 + 255
                // Min value: ~-2^32 - 255 - 255
                // int256 range: ±2^255 - 1
                decimalAdjustment = (
                    int256(expoX) - int256(expoY) - 
                    int256(uint256(_getTokenDecimalsById(tokenIdX))) + int256(uint256(_getTokenDecimalsById(tokenIdY))) - 
                    int256(uint256(scalingFactorTokenYExpo)) + int256(uint256(scalingFactorTokenXExpo))
                );
            }
            uint256 scaledPrice = priceY * price;
            uint256 scaledOraclePrice = priceX;

            if (decimalAdjustment > 0) {
                scaledOraclePrice *= 10 ** uint256(decimalAdjustment);
            } else {
                scaledPrice *= 10 ** uint256(-decimalAdjustment);
            }

            if (isAsk) {
                require(
                    scaledPrice * (BASIS_POINTS_DIVISOR + uint256(maxOrderDistanceBps)) >= scaledOraclePrice * BASIS_POINTS_DIVISOR,
                    ErrorReporter.PriceTooSmall()
                );
            } else {
                require(
                    scaledPrice * BASIS_POINTS_DIVISOR <= scaledOraclePrice * (BASIS_POINTS_DIVISOR + uint256(maxOrderDistanceBps)),
                    ErrorReporter.PriceTooBig()
                );
            }
        }

        (orderId, executedShares, executedValue, aggressiveFee) = lob.placeOrder(
            isAsk,
            quantity,
            price,
            maxCommission,
            marketOnly,
            postOnly,
            true,
            expires
        );

        uint128 remainShares = marketOnly ? 0 : quantity - executedShares;

        // add remainShares to reserves
        if (remainShares > 0) {
            if (isAsk) {
                lobReservesByTokenId[tokenIdX] += remainShares * scalingFactorTokenX;

            } else {
                uint256 remainValue = remainShares * price;
                uint256 passiveFee = remainValue.mulWadUp(passiveCommissionRate);
                lobReservesByTokenId[tokenIdY] += (remainValue + passiveFee) * scalingFactorTokenY;
            }
        }

        if (shouldControlPrices) {
            _validateLPPriceAndDistributeFees();
        }
        _sync(tokenIdX);
        _sync(tokenIdY);
    }

    function _claimOrder(uint8 lobId, uint64 orderId, bool onlyClaim, uint256 expires) internal whenNotPaused {
        (address lob, uint8 tokenIdX, uint8 tokenIdY,) = _getLobById(lobId);

        (
            uint256 scalingFactorTokenX,
            uint256 scalingFactorTokenY,
            ,
            ,
            ,
            ,
            address askTrie,
            address bidTrie,
            ,
            ,
            uint64 passiveCommissionRate,
            ,
        ) = IOnchainCLOB(payable(lob)).getConfig();

        (bool isAsk, uint72 price) = _extractDirectionAndPrice(orderId);
        address trie = isAsk ? askTrie : bidTrie;

        (uint128 totalShares, uint128 remainShares) = ITrie(payable(trie)).getOrderInfo(orderId | 0x1);

        IOnchainCLOB(payable(lob)).claimOrder(address(this), orderId, onlyClaim, true, false, expires);

        uint128 executedShares = totalShares - remainShares;
        uint128 returnedShares = onlyClaim
            ? executedShares
            : totalShares;

        if (isAsk) {
            lobReservesByTokenId[tokenIdX] -= returnedShares * scalingFactorTokenX;
        } else {
            uint256 returnedValue = returnedShares * price;
            uint256 passiveFee = returnedValue.mulWadUp(passiveCommissionRate);
            uint256 returnedAmount = (returnedValue + passiveFee) * scalingFactorTokenY;
            uint256 lobReservesTokenY = lobReservesByTokenId[tokenIdY];

            uint256 newReservesTokenY;
            // possible minor error accumulation in passiveFee
            if (returnedAmount <= lobReservesTokenY) {
                unchecked {
                    newReservesTokenY = lobReservesTokenY - returnedAmount;
                }
            }
            lobReservesByTokenId[tokenIdY] = newReservesTokenY;
        }

        _sync(tokenIdX);
        _sync(tokenIdY);
    }

    function _isAsk(uint64 orderId) internal pure returns (bool) {
        return (orderId & uint64(0x1)) == 0x1;
    }

    /// @notice Extracts the direction and price from the given order ID.
    /// @param orderId The unique identifier of the order.
    /// @return isAsk A boolean indicating if the order is an ask (true) or a bid (false).
    /// @return price The price of the order.
    function _extractDirectionAndPrice(uint64 orderId) internal pure returns (bool isAsk, uint72 price) {
        isAsk = _isAsk(orderId);

        uint24 packedPrice = uint24(orderId >> (nonceLength + 1));

        if (isAsk) {
            unchecked{
                packedPrice = type(uint24).max - packedPrice;
            }
        }

        price = _unPackFP24(packedPrice);
    }

    /// @dev Converts a uint24 floating point number into a uint72 number.
    /// @param p The uint24 floating point number to be converted.
    /// @return a The uint72 number representation of the input floating point number.
    function _unPackFP24(uint24 p) internal pure returns (uint72) {
        uint72 e = uint72(p >> 20);
        uint72 a = uint72(p & 0xfffff);

        require(0 < a && a <= 999999, ErrorReporter.InvalidFloatingPointRepresentation());
        a *= uint72(10 ** e);

        return a;
    }

    function _log10(uint256 value) internal pure returns (uint8 l) {
        require(value > 0, ErrorReporter.WrongNumber());

        while (value != 1) {
            require(value % 10 == 0, ErrorReporter.WrongNumber());
            l += 1;
            value /= 10;
        }
    }
}
