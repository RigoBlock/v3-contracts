// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity >=0.8.0 <0.9.0;

import {Order} from "gmx-synthetics/order/Order.sol";
import {IBaseOrderUtils} from "gmx-synthetics/order/IBaseOrderUtils.sol";

/// @title IAGmxV2 - Interface for the GMX v2 adapter.
interface IAGmxV2 {
    /// @notice Thrown when the adapter is called directly instead of via delegatecall.
    error DirectCallNotAllowed();

    /// @notice Thrown when deploying on a chain other than Arbitrum.
    error NotArbitrum();

    /// @notice Thrown when the caller passes an unsupported order type.
    error InvalidOrderType();

    /// @notice Thrown when the market's index token has no on-chain price path.
    error UnpricedIndexToken(address indexToken);

    /// @notice Emitted when the pool's combined WETH + native ETH balance is insufficient to cover the execution fee.
    error InsufficientNativeBalance();

    // =========================================================================
    // Functions
    // =========================================================================

    /// @notice Creates a GMX order.
    /// @param params The GMX order parameters.
    /// @return orderKey The unique key of the created GMX order.
    function createOrder(IBaseOrderUtils.CreateOrderParams calldata params) external returns (bytes32 orderKey);

    /// @notice Updates size, price or fee of an existing pending GMX order.
    /// @param key The unique order key to update.
    /// @param sizeDeltaUsd New size delta in USD (GMX 10^30 precision).
    /// @param acceptablePrice New acceptable execution price.
    /// @param triggerPrice New trigger price for limit/stop-loss orders.
    /// @param minOutputAmount New minimum output amount.
    /// @param validFromTime New valid-from timestamp.
    /// @param decreasePositionSwapType Requested decrease-position swap type.
    /// @param autoCancel New auto-cancel flag.
    function updateOrder(
        bytes32 key,
        uint256 sizeDeltaUsd,
        uint256 acceptablePrice,
        uint256 triggerPrice,
        uint256 minOutputAmount,
        uint256 validFromTime,
        Order.DecreasePositionSwapType decreasePositionSwapType,
        bool autoCancel
    ) external;

    /// @notice Cancels a pending GMX order and recovers collateral / execution fees back to the pool.
    /// @param key The order key to cancel.
    function cancelOrder(bytes32 key) external;

    /// @notice Claims accumulated funding fees for one or more market/token pairs.
    /// @param markets Array of GMX market addresses to claim from.
    /// @param tokens Array of token addresses corresponding to each market.
    /// @param receiver Ignored — overridden to address(this) to ensure funds stay in the pool.
    function claimFundingFees(address[] calldata markets, address[] calldata tokens, address receiver) external;

    /// @notice Claims collateral freed from positions where the negative price impact threshold was exceeded.
    /// @param markets Array of GMX market addresses to claim from.
    /// @param tokens Array of token addresses corresponding to each market.
    /// @param timeKeys Array of time bucket keys identifying each claimable collateral batch.
    /// @param receiver Ignored — overridden to address(this) to ensure funds stay in the pool.
    function claimCollateral(
        address[] calldata markets,
        address[] calldata tokens,
        uint256[] calldata timeKeys,
        address receiver
    ) external;
}
