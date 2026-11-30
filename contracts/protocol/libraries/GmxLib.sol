// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity ^0.8.0;

import {WRAPPED_NATIVE, _GMX_READER, _GMX_DATA_STORE, _GMX_REFERRAL_STORAGE, _GMX_CHAINLINK_PRICE_FEED} from "../types/GmxConstants.sol";

import {Price} from "gmx-synthetics/price/Price.sol";
import {Market} from "gmx-synthetics/market/Market.sol";
import {Position} from "gmx-synthetics/position/Position.sol";
import {Order} from "gmx-synthetics/order/Order.sol";
import {Reader} from "gmx-synthetics/reader/Reader.sol";
import {ReaderPositionUtils} from "gmx-synthetics/reader/ReaderPositionUtils.sol";
import {ReaderUtils} from "gmx-synthetics/reader/ReaderUtils.sol";
import {MarketUtils} from "gmx-synthetics/market/MarketUtils.sol";
import {OracleUtils} from "gmx-synthetics/oracle/OracleUtils.sol";
import {ChainlinkPriceFeedProvider} from "gmx-synthetics/oracle/ChainlinkPriceFeedProvider.sol";
import {DataStore} from "gmx-synthetics/data/DataStore.sol";
import {IReferralStorage} from "gmx-synthetics/referral/IReferralStorage.sol";
import {AppTokenBalance} from "../types/ExternalApp.sol";
import {GmxClaimableHelpers} from "../types/GmxClaimableHelpers.sol";
import {GmxFallback} from "../types/GmxFallback.sol";
import {GmxCallbackLib} from "./GmxCallbackLib.sol";
import {SafeCast} from "@openzeppelin-legacy/contracts/utils/math/SafeCast.sol";

/// @title GmxLib
/// @notice NAV-only GMX v2 helpers. Keeps the adapter surface out of the NAV
///  code path so the `EApps` family stays as small as possible.
library GmxLib {
    using SafeCast for uint256;

    struct TokenPrice {
        address token;
        Price.Props price;
    }

    function getGmxPositionBalances(address account) internal view returns (AppTokenBalance[] memory balances) {
        (AppTokenBalance[] memory posBal, bool positionTracksNative) = _getExecutedPositionBalances(account);
        (AppTokenBalance[] memory ordBal, bool orderTracksNative) = _getPendingOrderBalances(account);
        AppTokenBalance[] memory cbBal = _getClaimableBalances(account);

        uint256 total = posBal.length + ordBal.length + cbBal.length;
        if (total == 0) return balances;

        bool trackNative = positionTracksNative || orderTracksNative;
        balances = new AppTokenBalance[](total + (trackNative ? 1 : 0));
        uint256 offset = _copyBalances(balances, 0, posBal);
        offset = _copyBalances(balances, offset, ordBal);
        offset = _copyBalances(balances, offset, cbBal);
        if (trackNative) {
            balances[offset] = AppTokenBalance({token: address(0), amount: 1});
        }
    }

    /// @notice Returns the best available GMX price for `token`.
    /// @dev Tries the GMX Chainlink price provider first, falls back to a hardcoded Chainlink aggregator.
    ///  Returns a zero Price.Props when the token cannot be priced or the fallback is stale/invalid.
    function getGmxPrice(address token) internal view returns (Price.Props memory price) {
        try ChainlinkPriceFeedProvider(_GMX_CHAINLINK_PRICE_FEED).getOraclePrice(token, "") returns (
            OracleUtils.ValidatedPrice memory validated
        ) {
            price = Price.Props({min: validated.min, max: validated.max});
        } catch {
            price = GmxFallback.getFallbackPrice(token);
        }
    }

    function _getExecutedPositionBalances(
        address account
    ) private view returns (AppTokenBalance[] memory balances, bool trackNative) {
        Position.Props[] memory positions = Reader(_GMX_READER).getAccountPositions(
            DataStore(_GMX_DATA_STORE),
            account,
            0,
            type(uint256).max
        );
        if (positions.length == 0) return (balances, false);

        (
            ReaderPositionUtils.PositionInfo[] memory posInfos,
            Market.Props[] memory marketStructs,
            MarketUtils.MarketPrices[] memory marketPrices
        ) = _fetchPositionInfos(positions, account);

        if (posInfos.length == 0) return _collateralOnlyBalances(positions, marketStructs);

        return _buildPositionBalances(posInfos, marketStructs, marketPrices);
    }

    function _buildPositionBalances(
        ReaderPositionUtils.PositionInfo[] memory posInfos,
        Market.Props[] memory marketStructs,
        MarketUtils.MarketPrices[] memory marketPrices
    ) private pure returns (AppTokenBalance[] memory balances, bool trackNative) {
        AppTokenBalance[] memory tmp = new AppTokenBalance[](posInfos.length * 3);
        uint256 count;
        for (uint256 i; i < posInfos.length; ++i) {
            count = _appendGmxPosBalances(tmp, count, posInfos[i], marketStructs[i], marketPrices[i]);
            if (_positionUsesWrappedNative(posInfos[i].position, marketStructs[i])) trackNative = true;
        }
        balances = new AppTokenBalance[](count);
        for (uint256 i; i < count; ++i) {
            balances[i] = tmp[i];
        }
    }

    function _fetchPositionInfos(
        Position.Props[] memory positions,
        address account
    )
        private
        view
        returns (
            ReaderPositionUtils.PositionInfo[] memory posInfos,
            Market.Props[] memory marketStructs,
            MarketUtils.MarketPrices[] memory marketPrices
        )
    {
        uint256 n = positions.length;
        address[] memory markets = new address[](n);
        marketStructs = new Market.Props[](n);
        marketPrices = new MarketUtils.MarketPrices[](n);

        TokenPrice[] memory tokenCache = new TokenPrice[](n * 3);
        uint256 tokenCacheCount;

        for (uint256 i; i < n; ++i) {
            address mktAddr = positions[i].addresses.market;
            markets[i] = mktAddr;

            uint256 seenAt = _findAddress(markets, i, mktAddr);
            marketStructs[i] = seenAt == i
                ? Reader(_GMX_READER).getMarket(DataStore(_GMX_DATA_STORE), mktAddr)
                : marketStructs[seenAt];

            Price.Props memory price;
            (price, tokenCacheCount) = _cachedTokenPrice(tokenCache, marketStructs[i].indexToken, tokenCacheCount);
            marketPrices[i].indexTokenPrice = price;
            (price, tokenCacheCount) = _cachedTokenPrice(tokenCache, marketStructs[i].longToken, tokenCacheCount);
            marketPrices[i].longTokenPrice = price;
            (price, tokenCacheCount) = _cachedTokenPrice(tokenCache, marketStructs[i].shortToken, tokenCacheCount);
            marketPrices[i].shortTokenPrice = price;
        }

        try
            Reader(_GMX_READER).getAccountPositionInfoList(
                DataStore(_GMX_DATA_STORE),
                IReferralStorage(_GMX_REFERRAL_STORAGE),
                account,
                markets,
                marketPrices,
                address(0),
                0,
                type(uint256).max
            )
        returns (ReaderPositionUtils.PositionInfo[] memory result) {
            posInfos = result;
        } catch {}
    }

    function _findAddress(address[] memory arr, uint256 count, address target) private pure returns (uint256) {
        for (uint256 i; i < count; ++i) {
            if (arr[i] == target) return i;
        }
        return count;
    }

    function _cachedTokenPrice(
        TokenPrice[] memory cache,
        address token,
        uint256 count
    ) private view returns (Price.Props memory price, uint256 newCount) {
        for (uint256 i; i < count; ++i) {
            if (cache[i].token == token) {
                return (cache[i].price, count);
            }
        }
        price = getGmxPrice(token);
        cache[count] = TokenPrice({token: token, price: price});
        newCount = count + 1;
    }

    function _getClaimableBalances(address account) private view returns (AppTokenBalance[] memory balances) {
        GmxCallbackLib.GmxCallbackSlot storage callbackData = GmxCallbackLib.gmxCallbackData();
        uint256 marketCount = GmxCallbackLib.trackedMarketsCount();
        uint256 keyCount = callbackData.claimableCollateralKeys.values.length;
        if (marketCount == 0 && keyCount == 0) return balances;

        AppTokenBalance[] memory tmp = new AppTokenBalance[](marketCount * 2 + keyCount);
        uint256 count;

        for (uint256 i; i < marketCount; ++i) {
            address market = GmxCallbackLib.trackedMarketAt(i);
            Market.Props memory mkt;
            try Reader(_GMX_READER).getMarket(DataStore(_GMX_DATA_STORE), market) returns (Market.Props memory result) {
                mkt = result;
            } catch {
                continue;
            }

            uint256 longAmount = GmxClaimableHelpers.getClaimableFundingAmount(market, mkt.longToken, account);
            if (longAmount > 0) {
                tmp[count++] = AppTokenBalance({token: mkt.longToken, amount: longAmount.toInt256()});
            }

            if (mkt.shortToken != mkt.longToken) {
                uint256 shortAmount = GmxClaimableHelpers.getClaimableFundingAmount(market, mkt.shortToken, account);
                if (shortAmount > 0) {
                    tmp[count++] = AppTokenBalance({token: mkt.shortToken, amount: shortAmount.toInt256()});
                }
            }
        }

        bool hasPendingCollateral;
        address pendingCollateralToken;
        for (uint256 i; i < keyCount; ++i) {
            bytes32 key = callbackData.claimableCollateralKeys.values[i];
            GmxCallbackLib.ClaimableCollateralInfo memory info = callbackData.claimableCollateralInfo[key];
            GmxClaimableHelpers.ClaimableCollateralStatus memory status = GmxClaimableHelpers
                .getClaimableCollateralAmount(key, info, account);
            if (status.amount > 0) {
                tmp[count++] = AppTokenBalance({token: info.token, amount: status.amount.toInt256()});
            } else if (!hasPendingCollateral && status.hasPending) {
                hasPendingCollateral = true;
                pendingCollateralToken = info.token;
            }
        }

        if (count == 0 && hasPendingCollateral) {
            tmp[count++] = AppTokenBalance({token: pendingCollateralToken, amount: 1});
        }

        balances = new AppTokenBalance[](count);
        for (uint256 i; i < count; ++i) {
            balances[i] = tmp[i];
        }
    }

    function _getPendingOrderBalances(
        address account
    ) private view returns (AppTokenBalance[] memory balances, bool trackNative) {
        ReaderUtils.OrderInfo[] memory orders;
        try Reader(_GMX_READER).getAccountOrders(DataStore(_GMX_DATA_STORE), account, 0, type(uint256).max) returns (
            ReaderUtils.OrderInfo[] memory result
        ) {
            orders = result;
        } catch {
            return (balances, false);
        }

        uint256 n = orders.length;
        if (n == 0) return (balances, false);

        AppTokenBalance[] memory tmp = new AppTokenBalance[](n * 2);
        address[] memory markets = new address[](n);
        Market.Props[] memory marketStructs = new Market.Props[](n);
        uint256 marketCount;
        uint256 count;

        for (uint256 i; i < n; ++i) {
            Order.OrderType ot = orders[i].order.numbers.orderType;
            bool isIncrease = ot == Order.OrderType.MarketIncrease || ot == Order.OrderType.LimitIncrease;

            address colToken = orders[i].order.addresses.initialCollateralToken;
            uint256 amount = orders[i].order.numbers.initialCollateralDeltaAmount;
            uint256 fee = orders[i].order.numbers.executionFee;

            if (isIncrease && amount > 0) {
                tmp[count++] = AppTokenBalance({token: colToken, amount: amount.toInt256()});
            }

            if (fee > 0) {
                tmp[count++] = AppTokenBalance({token: WRAPPED_NATIVE, amount: fee.toInt256()});
            }

            (bool shouldTrackNative, uint256 newMarketCount) = _orderUsesWrappedNative(
                orders[i].order,
                markets,
                marketStructs,
                marketCount
            );
            marketCount = newMarketCount;
            if (shouldTrackNative) trackNative = true;
        }

        balances = new AppTokenBalance[](count);
        for (uint256 i; i < count; ++i) {
            balances[i] = tmp[i];
        }
    }

    function _orderUsesWrappedNative(
        Order.Props memory order,
        address[] memory markets,
        Market.Props[] memory marketStructs,
        uint256 marketCount
    ) private view returns (bool trackNative, uint256 newMarketCount) {
        newMarketCount = marketCount;
        if (order.addresses.initialCollateralToken == WRAPPED_NATIVE) return (true, newMarketCount);

        uint256 seenAt = _findAddress(markets, marketCount, order.addresses.market);
        if (seenAt == marketCount) {
            try Reader(_GMX_READER).getMarket(DataStore(_GMX_DATA_STORE), order.addresses.market) returns (
                Market.Props memory market
            ) {
                markets[marketCount] = order.addresses.market;
                marketStructs[marketCount] = market;
                newMarketCount = marketCount + 1;
            } catch {
                return (true, newMarketCount);
            }
        }
        return (
            (order.flags.isLong ? marketStructs[seenAt].longToken : marketStructs[seenAt].shortToken) == WRAPPED_NATIVE,
            newMarketCount
        );
    }

    function _appendGmxPosBalances(
        AppTokenBalance[] memory tmp,
        uint256 count,
        ReaderPositionUtils.PositionInfo memory posInfo,
        Market.Props memory mkt,
        MarketUtils.MarketPrices memory mktPrices
    ) private pure returns (uint256) {
        address colToken = posInfo.position.addresses.collateralToken;
        int256 net = _computeGmxNetCollateral(posInfo, mktPrices.indexTokenPrice);
        uint256 cl = posInfo.fees.funding.claimableLongTokenAmount;
        uint256 cs = posInfo.fees.funding.claimableShortTokenAmount;

        if (net > 0 || (cl == 0 && cs == 0)) {
            tmp[count++] = AppTokenBalance({token: colToken, amount: net > 0 ? net : int256(1)});
        }

        if (cl > 0) {
            tmp[count++] = AppTokenBalance({token: mkt.longToken, amount: cl.toInt256()});
        }

        if (cs > 0) {
            tmp[count++] = AppTokenBalance({token: mkt.shortToken, amount: cs.toInt256()});
        }

        return count;
    }

    function _computeGmxNetCollateral(
        ReaderPositionUtils.PositionInfo memory posInfo,
        Price.Props memory indexPrice
    ) private pure returns (int256 netCollateral) {
        Price.Props memory colPrice = posInfo.fees.collateralTokenPrice;

        // If prices are unavailable, ignore PnL, impact, and fees rather than fabricating them.
        // Pool operations continue with the collateral-only approximation, as documented.
        if (colPrice.min == 0 || colPrice.max == 0 || indexPrice.min == 0 || indexPrice.max == 0) {
            return posInfo.position.numbers.collateralAmount.toInt256();
        }

        (int256 basePnlCollateral, int256 impactCollateral) = _getPnlCollaterals(posInfo, colPrice);

        netCollateral =
            posInfo.position.numbers.collateralAmount.toInt256() +
            basePnlCollateral +
            impactCollateral -
            posInfo.fees.totalCostAmount.toInt256();
    }

    /// @notice Converts both PnL components of a position from USD to collateral units.
    function _getPnlCollaterals(
        ReaderPositionUtils.PositionInfo memory posInfo,
        Price.Props memory price
    ) private pure returns (int256 basePnlCollateral, int256 impactCollateral) {
        basePnlCollateral = _usdToCollateral(posInfo.basePnlUsd, price);
        impactCollateral = _usdToCollateral(posInfo.executionPriceResult.totalImpactUsd, price);
    }

    function _usdToCollateral(int256 usd, Price.Props memory price) private pure returns (int256) {
        if (usd > 0) {
            return usd / int256(price.max);
        } else if (usd < 0) {
            return -int256(_ceilDiv(uint256(-usd), price.min));
        }
        return 0;
    }

    function _collateralOnlyBalances(
        Position.Props[] memory positions,
        Market.Props[] memory marketStructs
    ) private pure returns (AppTokenBalance[] memory balances, bool trackNative) {
        balances = new AppTokenBalance[](positions.length);
        for (uint256 i; i < positions.length; ++i) {
            balances[i] = AppTokenBalance({
                token: positions[i].addresses.collateralToken,
                amount: positions[i].numbers.collateralAmount.toInt256()
            });
            if (_positionUsesWrappedNative(positions[i], marketStructs[i])) trackNative = true;
        }
    }

    function _positionUsesWrappedNative(
        Position.Props memory position,
        Market.Props memory market
    ) private pure returns (bool) {
        return
            position.addresses.collateralToken == WRAPPED_NATIVE ||
            (position.flags.isLong ? market.longToken : market.shortToken) == WRAPPED_NATIVE;
    }

    function _ceilDiv(uint256 a, uint256 b) private pure returns (uint256) {
        if (a == 0 || b == 0) return 0;
        return (a - 1) / b + 1;
    }

    function _copyBalances(
        AppTokenBalance[] memory dst,
        uint256 offset,
        AppTokenBalance[] memory src
    ) private pure returns (uint256) {
        for (uint256 i; i < src.length; ++i) {
            dst[offset + i] = src[i];
        }
        return offset + src.length;
    }
}
