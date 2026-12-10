// SPDX-License-Identifier: BUSL-1.1
// Central Limit Order Book (CLOB) exchange
// (c) Long Gamma Labs, 2023-2025.
pragma solidity ^0.8.30;


import {Errors} from "./Errors.sol";


library FP24 {
    /// @dev Converts a uint72 number into a uint24 floating point representation.
    /// @param a The uint72 number to be converted.
    /// @return p The uint24 floating point representation of the input number.
    function packFP24(uint72 a) internal pure returns (uint24) {
        require(0 < a && a <= 999999000000000000000, Errors.InvalidPriceRange());

        uint72 threshold_number = 999999;
        uint8 e = 0;

        while (a > threshold_number) {
            require(a % 10 == 0, Errors.ExcessiveSignificantFigures());
            a /= 10;
            e++;
        }

        uint24 p = (uint24(e) << 20) | uint24(a);
        return p;
    }

    /// @dev Converts a uint24 floating point number into a uint72 number.
    /// @param p The uint24 floating point number to be converted.
    /// @return a The uint72 number representation of the input floating point number.
    function unPackFP24(uint24 p) internal pure returns (uint72) {
        uint72 e = uint72(p >> 20);
        uint72 a = uint72(p & 0xfffff);

        require(0 < a && a <= 999999, Errors.InvalidFloatingPointRepresentation());
        a *= uint72(10 ** e);

        return a;
    }
}
