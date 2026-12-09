// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity ^0.8.8;

import {_FLOAT_PRECISION} from "./GmxConstants.sol";

import {Price} from "gmx-synthetics/price/Price.sol";
import {IPriceFeed} from "gmx-synthetics/oracle/IPriceFeed.sol";
import {OracleUtils} from "gmx-synthetics/oracle/OracleUtils.sol";
import {ChainlinkPriceFeedProvider} from "gmx-synthetics/oracle/ChainlinkPriceFeedProvider.sol";

type Feed is uint168;

/// @dev Hardcoded Chainlink fallback feeds for GMX synthetic index tokens.
///  Each entry is packed as `uint168(feedAddress << 8 | exponent)`.
function getFallbackPriceFeed(address token) pure returns (Feed) {
    uint256 nibble = uint160(token) >> 156;
    uint168 packed;

    // GMX_FALLBACK_LOOKUP_START
    if (token == 0x0315441076FF6d3eA09814a2F90a1f980cF03e9e) packed = 0x46306f3795342117721d8ded50fbcf6df2b3cc1022;
    if (token == 0xc5dbD52Ae5a927Cf585B884011d0C7631C9974c6) packed = 0x5a0a07cd0e9e4754b3fec4fb1ee1a5babbaa605123;
    // GMX_FALLBACK_LOOKUP_END

    return Feed.wrap(packed);
}

/// @title GmxFallback
/// @notice Hardcoded Chainlink fallback feeds for GMX synthetic index tokens
///  that have a Data Stream feed but no on-chain `priceFeed`.
library GmxFallback {
    uint256 private constant _FALLBACK_HEARTBEAT = 26 hours;

    /// @dev Reads a hardcoded Chainlink fallback aggregator for tokens GMX prices via Data Streams. The multiplier is computed as
    ///  `10^60 / 10^feedDecimals / 10^tokenDecimals` so that `answer * multiplier / 1e30` yields a GMX 1e30 token-unit price.
    ///  The feed address and multiplier exponent are packed as `uint168(feedAddress << 8 | exponent)`.
    function getFallbackPrice(address token) internal view returns (Price.Props memory price) {
        uint256 packedData = uint256(Feed.unwrap(getFallbackPriceFeed(token)));
        address feed = address(uint160(packedData >> 8));
        if (feed == address(0)) return price;
        uint256 multiplier = 10 ** (packedData & type(uint8).max);

        try IPriceFeed(feed).latestRoundData() returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80) {
            if (answer <= 0) return price;
            if (updatedAt + _FALLBACK_HEARTBEAT < block.timestamp) return price;

            uint256 scaled = (uint256(answer) * multiplier) / _FLOAT_PRECISION;
            price = Price.Props({min: scaled, max: scaled});
        } catch {}
    }
}
