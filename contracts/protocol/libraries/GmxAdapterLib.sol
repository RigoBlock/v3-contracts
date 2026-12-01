// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity ^0.8.4;

import {GMX_ROUTER, _GMX_READER, _GMX_DATA_STORE, _GMX_ROLE_STORE, _GMX_CHAINLINK_PRICE_FEED, _MAX_GMX_POSITIONS, _GMX_CONTROLLER_ROLE, _KEY_FEE_BASE, _KEY_FEE_PER_ORACLE, _POSITION_SIZE_IN_USD_KEY, _KEY_FEE_MULTIPLIER, _KEY_INCREASE_ORDER_GAS, _KEY_DECREASE_ORDER_GAS, _FLOAT_PRECISION, _ORDER_ORACLE_PRICE_COUNT} from "../types/GmxConstants.sol";

import {Market} from "gmx-synthetics/market/Market.sol";
import {Position} from "gmx-synthetics/position/Position.sol";
import {Reader} from "gmx-synthetics/reader/Reader.sol";
import {OracleUtils} from "gmx-synthetics/oracle/OracleUtils.sol";
import {ChainlinkPriceFeedProvider} from "gmx-synthetics/oracle/ChainlinkPriceFeedProvider.sol";
import {RoleStore} from "gmx-synthetics/role/RoleStore.sol";
import {DataStore} from "gmx-synthetics/data/DataStore.sol";
import {GmxCallbackLib} from "./GmxCallbackLib.sol";
import {GmxClaimableHelpers} from "../types/GmxClaimableHelpers.sol";
import {GmxFallback} from "../types/GmxFallback.sol";

library GmxAdapterLib {
    error MaxGmxPositionsReached();
    error GmxRouterNotAuthorized();
    error ExecutionFeeExceedsMax();

    uint256 private constant _MAX_EXECUTION_FEE = 0.05 ether;
    uint256 internal constant CALLBACK_GAS_LIMIT = 500_000;

    /// @dev Reverts if the GMX ExchangeRouter lost the CONTROLLER role (e.g. after a GMX
    ///  contract rotation), which would make order writes and claims revert downstream.
    function assertRouterAuthorized() internal view {
        require(
            RoleStore(_GMX_ROLE_STORE).hasRole(address(GMX_ROUTER), _GMX_CONTROLLER_ROLE),
            GmxRouterNotAuthorized()
        );
    }

    function computeExecutionFee(bool isIncrease) internal view returns (uint256 executionFee) {
        DataStore ds = DataStore(_GMX_DATA_STORE);
        uint256 orderGasLimit = ds.getUint(isIncrease ? _KEY_INCREASE_ORDER_GAS : _KEY_DECREASE_ORDER_GAS);
        uint256 baseGasLimit = ds.getUint(_KEY_FEE_BASE) + _ORDER_ORACLE_PRICE_COUNT * ds.getUint(_KEY_FEE_PER_ORACLE);
        uint256 multiplierFactor = ds.getUint(_KEY_FEE_MULTIPLIER);
        uint256 callbackGasLimit = isIncrease ? 0 : CALLBACK_GAS_LIMIT;
        uint256 adjustedGasLimit = baseGasLimit +
            ((orderGasLimit + callbackGasLimit) * multiplierFactor) /
            _FLOAT_PRECISION;
        executionFee = adjustedGasLimit * tx.gasprice;
        require(executionFee <= _MAX_EXECUTION_FEE, ExecutionFeeExceedsMax());
    }

    function getMarket(address market) internal view returns (Market.Props memory) {
        return Reader(_GMX_READER).getMarket(DataStore(_GMX_DATA_STORE), market);
    }

    function getMarketTokens(address market) internal view returns (address longToken, address shortToken) {
        Market.Props memory mkt = getMarket(market);
        return (mkt.longToken, mkt.shortToken);
    }

    function isIndexTokenPriced(address token) internal view returns (bool) {
        if (token == address(0)) return false;
        try ChainlinkPriceFeedProvider(_GMX_CHAINLINK_PRICE_FEED).getOraclePrice(token, "") returns (
            OracleUtils.ValidatedPrice memory
        ) {
            return true;
        } catch {
            return GmxFallback.getFallbackPrice(token).min > 0;
        }
    }

    function assertPositionLimitNotReached(
        address account,
        address market,
        address collateralToken,
        bool isLong
    ) internal view {
        bytes32 positionKey = keccak256(abi.encode(account, market, collateralToken, isLong));
        if (DataStore(_GMX_DATA_STORE).getUint(keccak256(abi.encode(positionKey, _POSITION_SIZE_IN_USD_KEY))) > 0) {
            return;
        }

        require(
            Reader(_GMX_READER).getAccountPositions(DataStore(_GMX_DATA_STORE), account, 0, _MAX_GMX_POSITIONS).length <
                _MAX_GMX_POSITIONS,
            MaxGmxPositionsReached()
        );
    }

    function isMarketActive(address account, address market) internal view returns (bool) {
        Position.Props[] memory positions = Reader(_GMX_READER).getAccountPositions(
            DataStore(_GMX_DATA_STORE),
            account,
            0,
            type(uint256).max
        );
        for (uint256 i; i < positions.length; ++i) {
            if (positions[i].addresses.market == market) return true;
        }
        return false;
    }

    function hasClaimableFundingFees(address account, address market) internal view returns (bool) {
        Market.Props memory mkt = Reader(_GMX_READER).getMarket(DataStore(_GMX_DATA_STORE), market);
        if (GmxClaimableHelpers.getClaimableFundingAmount(market, mkt.longToken, account) > 0) return true;
        if (
            mkt.shortToken != mkt.longToken &&
            GmxClaimableHelpers.getClaimableFundingAmount(market, mkt.shortToken, account) > 0
        ) {
            return true;
        }
        return false;
    }

    function claimableCollateralAmount(bytes32 amountKey, address account) internal view returns (uint256) {
        GmxCallbackLib.ClaimableCollateralInfo memory info = GmxCallbackLib.gmxCallbackData().claimableCollateralInfo[
            amountKey
        ];
        if (info.token == address(0)) return 0;
        return GmxClaimableHelpers.getClaimableCollateralAmount(amountKey, info, account).amount;
    }
}
