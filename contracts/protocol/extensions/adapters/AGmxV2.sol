// SPDX-License-Identifier: Apache-2.0-or-later
// solhint-disable-next-line
pragma solidity 0.8.37;

import {ARBITRUM_CHAIN_ID, WRAPPED_NATIVE, GMX_ROUTER, _GMX_DATA_STORE} from "../../types/GmxConstants.sol";

import {EnumerableSet, AddressSet, Bytes32Set} from "../../libraries/EnumerableSet.sol";
import {ApplicationsLib, ApplicationsSlot} from "../../libraries/ApplicationsLib.sol";
import {ReentrancyGuardTransient} from "../../libraries/ReentrancyGuardTransient.sol";
import {SafeTransferLib} from "../../libraries/SafeTransferLib.sol";
import {StorageLib} from "../../libraries/StorageLib.sol";
import {Applications} from "../../types/Applications.sol";
import {IWETH9} from "../../interfaces/IWETH9.sol";
import {IEOracle} from "./interfaces/IEOracle.sol";
import {IAGmxV2} from "./interfaces/IAGmxV2.sol";
import {IEGmxCallback} from "./interfaces/IEGmxCallback.sol";
import {IMinimumVersion} from "./interfaces/IMinimumVersion.sol";
import {Order} from "gmx-synthetics/order/Order.sol";
import {Market} from "gmx-synthetics/market/Market.sol";
import {IBaseOrderUtils} from "gmx-synthetics/order/IBaseOrderUtils.sol";
import {BaseOrderHandler} from "gmx-synthetics/exchange/BaseOrderHandler.sol";
import {DataStore} from "gmx-synthetics/data/DataStore.sol";
import {Keys} from "gmx-synthetics/data/Keys.sol";
import {GmxCallbackLib} from "../../libraries/GmxCallbackLib.sol";
import {GmxAdapterLib} from "../../libraries/GmxAdapterLib.sol";
import {GmxClaimableHelpers} from "../../types/GmxClaimableHelpers.sol";

/// @title AGmxV2 - Facilitates smart pool interaction with the GMX v2 DEX.
/// @custom:security-contact security@rigoblock.com
contract AGmxV2 is IAGmxV2, IMinimumVersion, ReentrancyGuardTransient {
    using EnumerableSet for AddressSet;
    using EnumerableSet for Bytes32Set;
    using SafeTransferLib for address;
    using ApplicationsLib for ApplicationsSlot;

    string private constant _REQUIRED_VERSION = "4.4.1";

    address private immutable _adapter;

    constructor() {
        require(block.chainid == ARBITRUM_CHAIN_ID, NotArbitrum());
        _adapter = address(this);
    }

    modifier onlyDelegateCall() {
        require(address(this) != _adapter, DirectCallNotAllowed());
        _;
    }

    /// @inheritdoc IMinimumVersion
    function requiredVersion() external pure override returns (string memory) {
        return _REQUIRED_VERSION;
    }

    /// @inheritdoc IAGmxV2
    function createOrder(
        IBaseOrderUtils.CreateOrderParams memory params
    ) external override nonReentrant onlyDelegateCall returns (bytes32 orderKey) {
        GmxAdapterLib.assertRouterAuthorized();
        address orderVault = address(BaseOrderHandler(payable(address(GMX_ROUTER.orderHandler()))).orderVault());
        if (params.orderType == Order.OrderType.MarketIncrease) {
            return _createIncreaseOrder(params, orderVault);
        } else if (
            params.orderType == Order.OrderType.MarketDecrease ||
            params.orderType == Order.OrderType.LimitDecrease ||
            params.orderType == Order.OrderType.StopLossDecrease
        ) {
            return _createDecreaseOrder(params, orderVault);
        } else revert InvalidOrderType();
    }

    function _createIncreaseOrder(
        IBaseOrderUtils.CreateOrderParams memory params,
        address orderVault
    ) private returns (bytes32 orderKey) {
        GmxAdapterLib.assertPositionLimitNotReached(
            address(this),
            params.addresses.market,
            params.addresses.initialCollateralToken,
            params.isLong
        );

        Market.Props memory market = GmxAdapterLib.getMarket(params.addresses.market);
        // GMX accrues funding in both market tokens. The directional PnL token's feed is
        // enforced by _trackToken below; the other market token is never validated there.
        address fundingToken = params.isLong ? market.shortToken : market.longToken;
        require(
            IEOracle(address(this)).hasPriceFeed(fundingToken),
            EnumerableSet.TokenPriceFeedDoesNotExist(fundingToken)
        );

        _trackToken(params.addresses.initialCollateralToken);

        // Track the PnL token so keeper-driven closes/liquidations remain visible to NAV.
        address pnlToken = params.isLong ? market.longToken : market.shortToken;
        if (params.addresses.initialCollateralToken == WRAPPED_NATIVE || pnlToken == WRAPPED_NATIVE) {
            _trackToken(address(0));
        }
        if (pnlToken != params.addresses.initialCollateralToken) {
            _trackToken(pnlToken);
        }

        require(GmxAdapterLib.isIndexTokenPriced(market.indexToken), UnpricedIndexToken(market.indexToken));

        params.addresses.callbackContract = address(0);
        params.numbers.callbackGasLimit = 0;
        params.numbers.triggerPrice = 0;
        params.numbers.minOutputAmount = 0;
        params.numbers.validFromTime = 0;
        params.autoCancel = false;

        uint256 wethAmount = params.numbers.executionFee = GmxAdapterLib.computeExecutionFee(true);
        if (params.addresses.initialCollateralToken == WRAPPED_NATIVE) {
            wethAmount += params.numbers.initialCollateralDeltaAmount;
        } else {
            params.addresses.initialCollateralToken.safeTransfer(
                orderVault,
                params.numbers.initialCollateralDeltaAmount
            );
        }
        orderKey = _createOrder(params, orderVault, wethAmount);

        // Track the market now so funding fees are still queryable even if a future callback fails.
        _trackMarket(params.addresses.market);

        StorageLib.activeApplications().storeApplication(uint256(Applications.GMX_V2_POSITIONS));
    }

    function _createDecreaseOrder(
        IBaseOrderUtils.CreateOrderParams memory params,
        address orderVault
    ) private returns (bytes32 orderKey) {
        params.numbers.executionFee = GmxAdapterLib.computeExecutionFee(false);
        params.addresses.callbackContract = address(this);
        params.numbers.callbackGasLimit = GmxAdapterLib.CALLBACK_GAS_LIMIT;
        orderKey = _createOrder(params, orderVault, params.numbers.executionFee);
    }

    function _createOrder(
        IBaseOrderUtils.CreateOrderParams memory params,
        address orderVault,
        uint256 wethAmount
    ) private returns (bytes32 orderKey) {
        params.addresses.receiver = address(this);
        params.addresses.cancellationReceiver = address(this);
        params.addresses.uiFeeReceiver = address(this);
        params.addresses.swapPath = new address[](0);
        // NoSwap keeps output in the tracked collateral token; other modes could return
        // the untracked index token and break NAV accounting.
        params.decreasePositionSwapType = Order.DecreasePositionSwapType.NoSwap;
        params.shouldUnwrapNativeToken = false;
        params.referralCode = bytes32(0);
        params.dataList = new bytes32[](0);

        _ensureWeth(wethAmount);
        WRAPPED_NATIVE.safeTransfer(orderVault, wethAmount);
        // Register the saved callback only when it changed; liquidations and ADLs use this mapping.
        if (
            DataStore(_GMX_DATA_STORE).getAddress(Keys.savedCallbackContract(address(this), params.addresses.market)) !=
            address(this)
        ) {
            GMX_ROUTER.setSavedCallbackContract(params.addresses.market, address(this));
        }
        return GMX_ROUTER.createOrder(params);
    }

    /// @inheritdoc IAGmxV2
    function updateOrder(
        bytes32 key,
        uint256 sizeDeltaUsd,
        uint256 acceptablePrice,
        uint256 triggerPrice,
        uint256 minOutputAmount,
        uint256 validFromTime,
        Order.DecreasePositionSwapType,
        bool autoCancel
    ) external override nonReentrant onlyDelegateCall {
        GmxAdapterLib.assertRouterAuthorized();

        // Top up fee at current gas price; use decrease-order limit because updated orders may
        // still trigger the rebate callback.
        uint256 feeTopUp = GmxAdapterLib.computeExecutionFee(false);
        if (feeTopUp > 0) {
            _ensureWeth(feeTopUp);
            WRAPPED_NATIVE.safeTransfer(
                address(BaseOrderHandler(payable(address(GMX_ROUTER.orderHandler()))).orderVault()),
                feeTopUp
            );
        }

        GMX_ROUTER.updateOrder(
            key,
            sizeDeltaUsd,
            acceptablePrice,
            triggerPrice,
            minOutputAmount,
            validFromTime,
            Order.DecreasePositionSwapType.NoSwap,
            autoCancel
        );
    }

    /// @inheritdoc IAGmxV2
    function cancelOrder(bytes32 key) external override nonReentrant onlyDelegateCall {
        GmxAdapterLib.assertRouterAuthorized();

        // GMX refunds to cancellationReceiver (the pool).
        GMX_ROUTER.cancelOrder(key);
    }

    /// @inheritdoc IAGmxV2
    function claimFundingFees(
        address[] calldata markets,
        address[] calldata tokens,
        address // receiver — overridden to address(this) to ensure funds stay in the pool
    ) external override nonReentrant onlyDelegateCall {
        GmxAdapterLib.assertRouterAuthorized();

        for (uint256 i; i < tokens.length; ++i) {
            _trackToken(tokens[i]);
        }
        GMX_ROUTER.claimFundingFees(markets, tokens, address(this));

        // Prune tracked markets that no longer have open positions or outstanding
        // claimable funding fees. Keeps the NAV iteration set minimal.
        for (uint256 i; i < markets.length; ++i) {
            if (
                GmxCallbackLib.containsTrackedMarket(markets[i]) &&
                !GmxAdapterLib.isMarketActive(address(this), markets[i]) &&
                !GmxAdapterLib.hasClaimableFundingFees(address(this), markets[i])
            ) {
                GmxCallbackLib.removeTrackedMarket(markets[i]);
                emit IEGmxCallback.TrackedMarketRemoved(markets[i]);
            }
        }
    }

    /// @inheritdoc IAGmxV2
    function claimCollateral(
        address[] calldata markets,
        address[] calldata tokens,
        uint256[] calldata timeKeys,
        address // receiver — overridden to address(this) to ensure funds stay in the pool
    ) external override nonReentrant onlyDelegateCall {
        GmxAdapterLib.assertRouterAuthorized();

        for (uint256 i; i < tokens.length; ++i) {
            _trackToken(tokens[i]);
        }
        GMX_ROUTER.claimCollateral(markets, tokens, timeKeys, address(this));

        // Discard fully-claimed collateral keys so the NAV loop stops reading them.
        GmxCallbackLib.GmxCallbackSlot storage callbackData = GmxCallbackLib.gmxCallbackData();
        for (uint256 i; i < markets.length; ++i) {
            bytes32 amountKey = keccak256(
                abi.encode(
                    GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY,
                    markets[i],
                    tokens[i],
                    timeKeys[i],
                    address(this)
                )
            );
            GmxClaimableHelpers.ClaimableCollateralStatus memory status = GmxClaimableHelpers
                .getClaimableCollateralAmount(
                    amountKey,
                    callbackData.claimableCollateralInfo[amountKey],
                    address(this)
                );
            if (callbackData.claimableCollateralKeys.contains(amountKey) && !status.hasPending) {
                GmxCallbackLib.removeClaimableCollateralKey(amountKey);
                emit IEGmxCallback.ClaimableCollateralRemoved(amountKey);
            }
        }
    }

    /// @dev Adds `token` to the pool's active-tokens set for NAV visibility. Called at order-create
    ///  time because keeper settlement does not invoke the adapter. Native ETH is tracked explicitly
    ///  because keeper-created liquidation and ADL orders unwrap WETH payouts.
    function _trackToken(address token) private {
        StorageLib.activeTokensSet().addUnique(IEOracle(address(this)), token, StorageLib.pool().baseToken);
    }

    /// @dev Records `market` in callback storage so NAV can query post-close funding fees.
    function _trackMarket(address market) private {
        if (!GmxCallbackLib.containsTrackedMarket(market)) {
            GmxCallbackLib.addTrackedMarket(market);
            emit IEGmxCallback.TrackedMarketAdded(market);
        }
    }

    /// @dev Ensures the pool holds at least `amount` WETH, wrapping from native ETH if needed.
    function _ensureWeth(uint256 amount) private {
        uint256 wethBal = IWETH9(WRAPPED_NATIVE).balanceOf(address(this));
        if (wethBal < amount) {
            uint256 deficit = amount - wethBal;
            require(address(this).balance >= deficit, InsufficientNativeBalance());
            IWETH9(WRAPPED_NATIVE).deposit{value: deficit}();
        }
    }
}
