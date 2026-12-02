// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity ^0.8.0;

import {_GMX_DATA_STORE, _FLOAT_PRECISION} from "./GmxConstants.sol";

import {DataStore} from "gmx-synthetics/data/DataStore.sol";
import {GmxCallbackLib} from "../libraries/GmxCallbackLib.sol";

library GmxClaimableHelpers {
    struct ClaimableCollateralStatus {
        uint256 amount;
        uint256 navAmount;
        bool hasPending;
    }

    function getClaimableFundingAmount(address market, address token, address account) internal view returns (uint256) {
        return
            DataStore(_GMX_DATA_STORE).getUint(
                keccak256(abi.encode(GmxCallbackLib.CLAIMABLE_FUNDING_AMOUNT_KEY, market, token, account))
            );
    }

    function getClaimableCollateralAmount(
        bytes32 amountKey,
        GmxCallbackLib.ClaimableCollateralInfo memory info,
        address account
    ) internal view returns (ClaimableCollateralStatus memory status) {
        DataStore ds = DataStore(_GMX_DATA_STORE);
        uint256 amount = ds.getUint(amountKey);
        if (amount == 0) return status;

        bytes32 factorTimeKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_FACTOR_KEY, info.market, info.token, info.timeKey)
        );
        bytes32 factorKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_FACTOR_KEY, info.market, info.token, info.timeKey, account)
        );
        bytes32 reductionKey = keccak256(
            abi.encode(
                GmxCallbackLib.CLAIMABLE_COLLATERAL_REDUCTION_FACTOR_KEY,
                info.market,
                info.token,
                info.timeKey,
                account
            )
        );
        bytes32 claimedKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMED_COLLATERAL_AMOUNT_KEY, info.market, info.token, info.timeKey, account)
        );

        uint256 factor = ds.getUint(factorTimeKey);
        uint256 factorForAccount = ds.getUint(factorKey);
        if (factorForAccount > factor) factor = factorForAccount;

        uint256 reduction = ds.getUint(reductionKey);
        uint256 claimed = ds.getUint(claimedKey);
        if (factor == 0 && reduction == 0) {
            uint256 divisor = ds.getUint(GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY);
            uint256 maturityTime = info.timeKey * divisor;
            // If GMX changes the time divisor after the key is recorded, maturityTime can
            // move past block.timestamp. Treat it as not-yet-matured rather than reverting.
            uint256 timeDiff = block.timestamp > maturityTime ? block.timestamp - maturityTime : 0;
            if (timeDiff <= ds.getUint(GmxCallbackLib.CLAIMABLE_COLLATERAL_DELAY_KEY)) {
                status.navAmount = amount > claimed ? amount - claimed : 0;
                status.hasPending = status.navAmount > 0;
                return status;
            } else {
                factor = _FLOAT_PRECISION;
            }
        }

        factor = factor > reduction ? factor - reduction : 0;

        uint256 adjusted = (amount * factor) / _FLOAT_PRECISION;
        status.amount = adjusted > claimed ? adjusted - claimed : 0;
        status.navAmount = status.amount;
        // A partial-factor claim can leave claimed < amount with nothing left to claim.
        status.hasPending = status.amount > 0 || status.hasPending;
    }
}
