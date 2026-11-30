// SPDX-License-Identifier: Apache-2.0-or-later
// solhint-disable-next-line
pragma solidity 0.8.37;

import {ARBITRUM_CHAIN_ID, WRAPPED_NATIVE, GMX_ROUTER} from "../../types/GmxConstants.sol";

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
import {IBaseOrderUtils} from "gmx-synthetics/order/IBaseOrderUtils.sol";
import {BaseOrderHandler} from "gmx-synthetics/exchange/BaseOrderHandler.sol";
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
    uint256 private constant _MAX_EXECUTION_FEE = 0.05 ether;
    // Gas reserved for the decrease-order callback; benchmarked worst case ~349k.
    uint256 private constant _CALLBACK_GAS_LIMIT = 500_000;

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
    function createIncreaseOrder(
        IBaseOrderUtils.CreateOrderParams calldata params
    ) external override nonReentrant onlyDelegateCall returns (bytes32 orderKey) {
        GmxAdapterLib.assertRouterAuthorized();

        // Cap concurrent positions (new positions only; increasing an existing slot is allowed).
        GmxAdapterLib.assertPositionLimitNotReached(
            address(this),
            params.addresses.market,
            params.addresses.initialCollateralToken,
            params.isLong
        );

        // Increase orders have no per-order callback; factor=0 excludes callback gas from the fee.
        uint256 executionFee = GmxAdapterLib.computeExecutionFee(true, 0);
        require(executionFee <= _MAX_EXECUTION_FEE, ExecutionFeeExceedsMax());

        require(params.orderType == Order.OrderType.MarketIncrease, InvalidIncreaseOrderType());

        (address longToken, address shortToken) = GmxAdapterLib.getMarketTokens(params.addresses.market);
        // GMX accrues funding in both market tokens. The directional PnL token's feed is
        // enforced by _trackToken below; the other market token is never validated there.
        address fundingToken = params.isLong ? shortToken : longToken;
        require(
            IEOracle(address(this)).hasPriceFeed(fundingToken),
            EnumerableSet.TokenPriceFeedDoesNotExist(fundingToken)
        );

        _trackToken(params.addresses.initialCollateralToken);

        // Track the PnL token so keeper-driven closes/liquidations remain visible to NAV.
        address pnlToken = params.isLong ? longToken : shortToken;
        if (params.addresses.initialCollateralToken == WRAPPED_NATIVE || pnlToken == WRAPPED_NATIVE) {
            _trackToken(address(0));
        }
        if (pnlToken != params.addresses.initialCollateralToken) {
            _trackToken(pnlToken);
        }

        // Reject markets whose indexToken cannot be priced through the GMX provider or a hardcoded fallback.
        address indexToken = GmxAdapterLib.getMarketIndexToken(params.addresses.market);
        require(GmxAdapterLib.isIndexTokenPriced(indexToken), UnpricedIndexToken(indexToken));

        address orderVault = address(BaseOrderHandler(payable(address(GMX_ROUTER.orderHandler()))).orderVault());

        bool collateralIsWrappedNative = params.addresses.initialCollateralToken == WRAPPED_NATIVE;

        if (collateralIsWrappedNative) {
            // WETH collateral: GMX deducts fee from vault WNT, so send collateral + fee together.
            uint256 total = params.numbers.initialCollateralDeltaAmount + executionFee;
            _ensureWeth(total);
            WRAPPED_NATIVE.safeTransfer(orderVault, total);
        } else {
            _ensureWeth(executionFee);
            params.addresses.initialCollateralToken.safeTransfer(
                orderVault,
                params.numbers.initialCollateralDeltaAmount
            );
            WRAPPED_NATIVE.safeTransfer(orderVault, executionFee);
        }

        orderKey = GMX_ROUTER.createOrder(
            IBaseOrderUtils.CreateOrderParams({
                addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                    receiver: address(this),
                    cancellationReceiver: address(this),
                    callbackContract: address(0),
                    uiFeeReceiver: address(this),
                    market: params.addresses.market,
                    initialCollateralToken: params.addresses.initialCollateralToken,
                    swapPath: new address[](0)
                }),
                numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                    sizeDeltaUsd: params.numbers.sizeDeltaUsd,
                    initialCollateralDeltaAmount: params.numbers.initialCollateralDeltaAmount,
                    triggerPrice: 0,
                    acceptablePrice: params.numbers.acceptablePrice,
                    executionFee: executionFee,
                    callbackGasLimit: 0,
                    minOutputAmount: 0,
                    validFromTime: 0
                }),
                orderType: Order.OrderType.MarketIncrease,
                decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
                isLong: params.isLong,
                shouldUnwrapNativeToken: false,
                autoCancel: false,
                referralCode: bytes32(0),
                dataList: new bytes32[](0)
            })
        );

        // Register pool as the saved callback so liquidations/ADLs reach the extension.
        GMX_ROUTER.setSavedCallbackContract(params.addresses.market, address(this));

        // Track the market now (not only in the decrease callback) so funding fees are still
        // queryable even if a future callback fails.
        _trackMarket(params.addresses.market);

        StorageLib.activeApplications().storeApplication(uint256(Applications.GMX_V2_POSITIONS));
    }

    /// @inheritdoc IAGmxV2
    function createDecreaseOrder(
        IBaseOrderUtils.CreateOrderParams calldata params
    ) external override nonReentrant onlyDelegateCall returns (bytes32 orderKey) {
        GmxAdapterLib.assertRouterAuthorized();

        // Decrease orders reserve callback gas so afterOrderExecution can record claimable rebates.
        uint256 executionFee = GmxAdapterLib.computeExecutionFee(false, _CALLBACK_GAS_LIMIT);
        require(executionFee <= _MAX_EXECUTION_FEE, ExecutionFeeExceedsMax());

        address orderVault = address(BaseOrderHandler(payable(address(GMX_ROUTER.orderHandler()))).orderVault());
        require(
            params.orderType == Order.OrderType.MarketDecrease ||
                params.orderType == Order.OrderType.LimitDecrease ||
                params.orderType == Order.OrderType.StopLossDecrease,
            InvalidDecreaseOrderType()
        );
        _ensureWeth(executionFee);
        WRAPPED_NATIVE.safeTransfer(orderVault, executionFee);

        orderKey = GMX_ROUTER.createOrder(
            IBaseOrderUtils.CreateOrderParams({
                addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                    receiver: address(this),
                    cancellationReceiver: address(this),
                    callbackContract: address(this),
                    uiFeeReceiver: address(this),
                    market: params.addresses.market,
                    initialCollateralToken: params.addresses.initialCollateralToken,
                    swapPath: new address[](0)
                }),
                numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                    sizeDeltaUsd: params.numbers.sizeDeltaUsd,
                    initialCollateralDeltaAmount: params.numbers.initialCollateralDeltaAmount,
                    triggerPrice: params.numbers.triggerPrice,
                    acceptablePrice: params.numbers.acceptablePrice,
                    executionFee: executionFee,
                    callbackGasLimit: _CALLBACK_GAS_LIMIT,
                    minOutputAmount: params.numbers.minOutputAmount,
                    validFromTime: params.numbers.validFromTime
                }),
                orderType: params.orderType,
                // NoSwap keeps output in the tracked collateral token; other modes could return
                // the untracked index token and break NAV accounting.
                decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
                isLong: params.isLong,
                shouldUnwrapNativeToken: false,
                autoCancel: params.autoCancel,
                referralCode: bytes32(0),
                dataList: new bytes32[](0)
            })
        );

        // Re-register saved callback in case this market was opened through a prior adapter.
        GMX_ROUTER.setSavedCallbackContract(params.addresses.market, address(this));
    }

    /// @inheritdoc IAGmxV2
    function updateOrder(
        bytes32 key,
        uint256 sizeDeltaUsd,
        uint256 acceptablePrice,
        uint256 triggerPrice,
        uint256 minOutputAmount,
        uint256 validFromTime,
        bool autoCancel
    ) external override nonReentrant onlyDelegateCall {
        GmxAdapterLib.assertRouterAuthorized();

        // Top up fee at current gas price; use decrease-order limit because updated orders may
        // still trigger the rebate callback.
        uint256 feeTopUp = GmxAdapterLib.computeExecutionFee(false, _CALLBACK_GAS_LIMIT);
        require(feeTopUp <= _MAX_EXECUTION_FEE, ExecutionFeeExceedsMax());
        if (feeTopUp > 0) {
            address orderVault = address(BaseOrderHandler(payable(address(GMX_ROUTER.orderHandler()))).orderVault());
            _ensureWeth(feeTopUp);
            WRAPPED_NATIVE.safeTransfer(orderVault, feeTopUp);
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
