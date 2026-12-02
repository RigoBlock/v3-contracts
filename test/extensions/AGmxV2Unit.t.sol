// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity 0.8.37;

import {ARBITRUM_CHAIN_ID, WRAPPED_NATIVE, GMX_ROUTER, _GMX_READER, _GMX_DATA_STORE, _GMX_ROLE_STORE, _GMX_CONTROLLER_ROLE} from "../../contracts/protocol/types/GmxConstants.sol";

import {Test} from "forge-std/Test.sol";
import {Reader} from "gmx-synthetics/reader/Reader.sol";
import {RoleStore} from "gmx-synthetics/role/RoleStore.sol";
import {OrderHandler} from "gmx-synthetics/exchange/OrderHandler.sol";
import {ExchangeRouter} from "gmx-synthetics/router/ExchangeRouter.sol";
import {OracleUtils} from "gmx-synthetics/oracle/OracleUtils.sol";
import {ChainlinkPriceFeedProvider} from "gmx-synthetics/oracle/ChainlinkPriceFeedProvider.sol";
import {DataStore} from "gmx-synthetics/data/DataStore.sol";
import {IPriceFeed} from "gmx-synthetics/oracle/IPriceFeed.sol";
import {IBaseOrderUtils} from "gmx-synthetics/order/IBaseOrderUtils.sol";
import {Market} from "gmx-synthetics/market/Market.sol";
import {Order} from "gmx-synthetics/order/Order.sol";
import {Position} from "gmx-synthetics/position/Position.sol";
import {IERC20} from "../../contracts/protocol/interfaces/IERC20.sol";
import {IWETH9} from "../../contracts/protocol/interfaces/IWETH9.sol";
import {StorageLib} from "../../contracts/protocol/libraries/StorageLib.sol";
import {EnumerableSet} from "../../contracts/protocol/libraries/EnumerableSet.sol";
import {GmxCallbackLib} from "../../contracts/protocol/libraries/GmxCallbackLib.sol";
import {GmxLib} from "../../contracts/protocol/libraries/GmxLib.sol";
import {GmxAdapterLib} from "../../contracts/protocol/libraries/GmxAdapterLib.sol";
import {AGmxV2} from "../../contracts/protocol/extensions/adapters/AGmxV2.sol";
import {IAGmxV2} from "../../contracts/protocol/extensions/adapters/interfaces/IAGmxV2.sol";
import {IEGmxCallback} from "../../contracts/protocol/extensions/adapters/interfaces/IEGmxCallback.sol";

/// @dev Selector-only view of the GMX ExchangeRouter getter. The concrete ExchangeRouter's
///  `orderHandler` is a public immutable, which cannot be referenced via Type.member.selector.
interface IRouterOrderHandler {
    function orderHandler() external view returns (address);
}

/// @dev Selector-only view of the GMX OrderHandler getter (public immutable, same
///  Type.member.selector limitation as above).
interface IHandlerOrderVault {
    function orderVault() external view returns (address);
}

/// @dev Proxy that delegatecalls an AGmxV2 adapter. Implements hasPriceFeed so
///  `_trackToken` and the market-token feed validation can exercise both the
///  priced and feedless paths (tokens default to priced; mark them feedless explicitly).
contract AGmxV2UnitProxy {
    address public immutable adapter;

    mapping(address token => bool feedless) public feedlessTokens;

    constructor(address _adapter) {
        adapter = _adapter;
    }

    function setFeedless(address token, bool feedless) external {
        feedlessTokens[token] = feedless;
    }

    function activeTokenPosition(address token) external view returns (uint256) {
        return StorageLib.activeTokensSet().positions[token];
    }

    function claimableCollateralKeyPosition(bytes32 key) external view returns (uint256) {
        return GmxCallbackLib.gmxCallbackData().claimableCollateralKeys.positions[key];
    }

    function exec(bytes calldata data) external payable returns (bytes memory) {
        (bool ok, bytes memory res) = adapter.delegatecall(data);
        if (!ok) {
            assembly {
                revert(add(res, 32), mload(res))
            }
        }
        return res;
    }

    function hasPriceFeed(address token) external view returns (bool) {
        return !feedlessTokens[token];
    }

    receive() external payable {}
}

/// @title AGmxV2UnitTest
/// @notice Non-fork unit tests for AGmxV2 pruning logic.
contract AGmxV2UnitTest is Test {
    AGmxV2 internal adapter;
    AGmxV2UnitProxy internal proxy;
    address internal market;
    address internal token;

    address internal constant GMX_CHAINLINK_PRICE_FEED = 0x90218fbb064b1475E4382b041Cc7ccF08AF718B0;

    function setUp() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        adapter = new AGmxV2();
        proxy = new AGmxV2UnitProxy(address(adapter));
        market = makeAddr("market");
        token = WRAPPED_NATIVE;

        // Base token == token so _trackToken returns early without oracle calls.
        vm.store(address(proxy), bytes32(uint256(StorageLib.POOL_INIT_SLOT) + 2), bytes32(uint256(uint160(token))));
    }

    /// @notice claimFundingFees removes a tracked market with no open position and no fees.
    function test_ClaimFundingFees_RemovesUnusedTrackedMarket() public {
        _setTrackedMarket(market);
        _mockRouterAuthorized();

        // No open positions.
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositions.selector),
            abi.encode(new Position.Props[](0))
        );

        // No claimable funding fees.
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(Market.Props({marketToken: market, indexToken: token, longToken: token, shortToken: token}))
        );
        vm.mockCall(_GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));

        // Mock router call.
        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        vm.mockCall(
            address(GMX_ROUTER),
            abi.encodeWithSelector(ExchangeRouter.claimFundingFees.selector, markets, tokens, address(proxy)),
            abi.encode(new uint256[](1))
        );

        vm.expectEmit(true, false, false, false);
        emit IEGmxCallback.TrackedMarketRemoved(market);

        proxy.exec(abi.encodeWithSelector(IAGmxV2.claimFundingFees.selector, markets, tokens, address(this)));
    }

    /// @notice claimCollateral removes a fully-claimed collateral key.
    function test_ClaimCollateral_RemovesFullyClaimedKey() public {
        uint256 timeKey = 1;
        _mockRouterAuthorized();
        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, address(proxy))
        );
        _setClaimableCollateralKey(amountKey);

        // claimCollateral amount is zero.
        vm.mockCall(_GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory timeKeys = new uint256[](1);
        timeKeys[0] = timeKey;

        vm.mockCall(
            address(GMX_ROUTER),
            abi.encodeWithSelector(ExchangeRouter.claimCollateral.selector, markets, tokens, timeKeys, address(proxy)),
            abi.encode(new uint256[](1))
        );

        vm.expectEmit(true, false, false, false);
        emit IEGmxCallback.ClaimableCollateralRemoved(amountKey);

        proxy.exec(abi.encodeWithSelector(IAGmxV2.claimCollateral.selector, markets, tokens, timeKeys, address(this)));
    }

    /// @notice A premature claim cannot discard collateral that is still unvested.
    function test_ClaimCollateral_UnvestedKeyRetained() public {
        uint256 timeKey = 1;
        _mockRouterAuthorized();
        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, address(proxy))
        );
        _setClaimableCollateralKey(amountKey);

        vm.mockCall(_GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(
            _GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, amountKey),
            abi.encode(uint256(100))
        );

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory timeKeys = new uint256[](1);
        timeKeys[0] = timeKey;
        vm.mockCall(
            address(GMX_ROUTER),
            abi.encodeWithSelector(ExchangeRouter.claimCollateral.selector, markets, tokens, timeKeys, address(proxy)),
            abi.encode(new uint256[](1))
        );

        proxy.exec(abi.encodeWithSelector(IAGmxV2.claimCollateral.selector, markets, tokens, timeKeys, address(this)));
        assertEq(proxy.claimableCollateralKeyPosition(amountKey), 1);
    }

    function _setTrackedMarket(address _market) internal {
        bytes32 slot = GmxCallbackLib.GMX_CALLBACK_DATA_SLOT;
        vm.store(address(proxy), slot, bytes32(uint256(1)));

        bytes32 arrayBase = keccak256(abi.encode(slot));
        vm.store(address(proxy), arrayBase, bytes32(uint256(uint160(_market))));

        bytes32 mappingBase = bytes32(uint256(slot) + 1);
        bytes32 positionSlot = keccak256(abi.encode(bytes32(uint256(uint160(_market))), mappingBase));
        vm.store(address(proxy), positionSlot, bytes32(uint256(1)));
    }

    function _setClaimableCollateralKey(bytes32 amountKey) internal {
        bytes32 slot = GmxCallbackLib.GMX_CALLBACK_DATA_SLOT;
        // claimableCollateralKeys struct starts 2 slots after trackedMarkets struct.
        bytes32 keysSlot = bytes32(uint256(slot) + 2);
        vm.store(address(proxy), keysSlot, bytes32(uint256(1)));

        bytes32 arrayBase = keccak256(abi.encode(keysSlot));
        vm.store(address(proxy), arrayBase, amountKey);

        bytes32 mappingBase = bytes32(uint256(keysSlot) + 1);
        bytes32 positionSlot = keccak256(abi.encode(amountKey, mappingBase));
        vm.store(address(proxy), positionSlot, bytes32(uint256(1)));

        // claimableCollateralInfo mapping base starts 4 slots after the slot origin.
        bytes32 infoBase = bytes32(uint256(slot) + 4);
        bytes32 infoSlot = keccak256(abi.encode(amountKey, infoBase));
        // token at offset 0, market at offset 1, timeKey at offset 2
        vm.store(address(proxy), infoSlot, bytes32(uint256(uint160(token))));
        vm.store(address(proxy), bytes32(uint256(infoSlot) + 1), bytes32(uint256(uint160(market))));
        vm.store(address(proxy), bytes32(uint256(infoSlot) + 2), bytes32(uint256(1)));
    }

    function _buildCreateOrderParams(
        address _market,
        address _collateralToken,
        bool _isLong
    ) internal pure returns (IBaseOrderUtils.CreateOrderParams memory) {
        return
            IBaseOrderUtils.CreateOrderParams({
                addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                    receiver: address(0),
                    cancellationReceiver: address(0),
                    callbackContract: address(0),
                    uiFeeReceiver: address(0),
                    market: _market,
                    initialCollateralToken: _collateralToken,
                    swapPath: new address[](0)
                }),
                numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                    sizeDeltaUsd: 1e30,
                    initialCollateralDeltaAmount: 1e18,
                    triggerPrice: 0,
                    acceptablePrice: 0,
                    executionFee: 0,
                    callbackGasLimit: 0,
                    minOutputAmount: 0,
                    validFromTime: 0
                }),
                orderType: Order.OrderType.MarketIncrease,
                decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
                isLong: _isLong,
                shouldUnwrapNativeToken: false,
                autoCancel: false,
                referralCode: bytes32(0),
                dataList: new bytes32[](0)
            });
    }

    /// @notice Order writes revert early when the ExchangeRouter no longer holds the
    ///  CONTROLLER role (e.g. after a GMX contract rotation).
    function test_CreateIncreaseOrder_RouterNotController_Reverts() public {
        _mockRouterUnauthorized();

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, true);

        vm.expectRevert(GmxAdapterLib.GmxRouterNotAuthorized.selector);
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    /// @notice Decrease orders revert with the same guard before any state change.
    function test_CreateDecreaseOrder_RouterNotController_Reverts() public {
        _mockRouterUnauthorized();

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, false);

        vm.expectRevert(GmxAdapterLib.GmxRouterNotAuthorized.selector);
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    /// @notice Order updates revert with the same guard before any state change.
    function test_UpdateOrder_RouterNotController_Reverts() public {
        _mockRouterUnauthorized();

        vm.expectRevert(GmxAdapterLib.GmxRouterNotAuthorized.selector);
        proxy.exec(
            abi.encodeWithSelector(
                IAGmxV2.updateOrder.selector,
                bytes32(uint256(1)),
                uint256(1e30),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                Order.DecreasePositionSwapType.NoSwap,
                false
            )
        );
    }

    /// @notice Order cancellations revert with the same guard before any state change.
    function test_CancelOrder_RouterNotController_Reverts() public {
        _mockRouterUnauthorized();

        vm.expectRevert(GmxAdapterLib.GmxRouterNotAuthorized.selector);
        proxy.exec(abi.encodeWithSelector(IAGmxV2.cancelOrder.selector, bytes32(uint256(1))));
    }

    /// @notice Funding-fee claims revert with the same guard: the claim would fail
    ///  downstream anyway once the router lost the CONTROLLER role.
    function test_ClaimFundingFees_RouterNotController_Reverts() public {
        _mockRouterUnauthorized();

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;

        vm.expectRevert(GmxAdapterLib.GmxRouterNotAuthorized.selector);
        proxy.exec(abi.encodeWithSelector(IAGmxV2.claimFundingFees.selector, markets, tokens, address(this)));
    }

    /// @notice Collateral claims revert with the same guard.
    function test_ClaimCollateral_RouterNotController_Reverts() public {
        _mockRouterUnauthorized();

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory timeKeys = new uint256[](1);

        vm.expectRevert(GmxAdapterLib.GmxRouterNotAuthorized.selector);
        proxy.exec(abi.encodeWithSelector(IAGmxV2.claimCollateral.selector, markets, tokens, timeKeys, address(this)));
    }

    function test_CreateOrder_SelectorMatchesGmx() public pure {
        assertEq(IAGmxV2.createOrder.selector, ExchangeRouter.createOrder.selector);
    }

    function test_UpdateOrder_SelectorMatchesGmx() public pure {
        assertEq(IAGmxV2.updateOrder.selector, ExchangeRouter.updateOrder.selector);
    }

    function test_UpdateOrder_CallerSwapTypeIsOverridden() public {
        _mockRouterAuthorized();
        vm.mockCall(_GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        bytes32 key = bytes32(uint256(1));
        vm.mockCall(address(GMX_ROUTER), abi.encodeWithSelector(ExchangeRouter.updateOrder.selector), abi.encode());

        vm.expectCall(
            address(GMX_ROUTER),
            abi.encodeWithSelector(
                ExchangeRouter.updateOrder.selector,
                key,
                uint256(1e30),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                Order.DecreasePositionSwapType.NoSwap,
                false
            )
        );
        proxy.exec(
            abi.encodeWithSelector(
                IAGmxV2.updateOrder.selector,
                key,
                uint256(1e30),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                Order.DecreasePositionSwapType.SwapPnlTokenToCollateralToken,
                false
            )
        );
    }

    function test_CreateOrder_CallerExecutionFeeIsOverridden() public {
        address indexToken = 0x0315441076FF6d3eA09814a2F90a1f980cF03e9e;
        vm.deal(address(proxy), 1 ether);
        _mockCreateOrderInfrastructure();
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(Market.Props({marketToken: market, indexToken: indexToken, longToken: token, shortToken: token}))
        );
        _mockIndexPrice(indexToken);
        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, true);
        params.numbers.executionFee = type(uint256).max;

        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    function test_CreateIncreaseOrder_UnmappedIndexToken_Reverts() public {
        address indexToken = makeAddr("unmappedIndexToken");
        vm.deal(address(proxy), 1 ether);

        _mockCreateOrderInfrastructure();

        // Market props: indexToken is unmapped.
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(Market.Props({marketToken: market, indexToken: indexToken, longToken: token, shortToken: token}))
        );
        // GMX provider has no feed for the unmapped token.
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, indexToken, ""),
            abi.encode("no price feed")
        );

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, true);

        vm.expectRevert(abi.encodeWithSelector(IAGmxV2.UnpricedIndexToken.selector, indexToken));
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    function test_CreateIncreaseOrder_MappedIndexToken_Succeeds() public {
        address indexToken = 0x0315441076FF6d3eA09814a2F90a1f980cF03e9e; // SPY / USD
        vm.deal(address(proxy), 1 ether);

        _mockCreateOrderInfrastructure();

        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(Market.Props({marketToken: market, indexToken: indexToken, longToken: token, shortToken: token}))
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, indexToken, ""),
            abi.encode(
                OracleUtils.ValidatedPrice(
                    indexToken,
                    1e30,
                    1e30,
                    1e30,
                    1e30,
                    block.timestamp,
                    GMX_CHAINLINK_PRICE_FEED
                )
            )
        );

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, true);

        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
        assertGt(proxy.activeTokenPosition(address(0)), 0, "native payout token must be NAV-tracked");
    }

    /// @notice WETH directional PnL activates native tracking even with non-WETH collateral.
    function test_CreateIncreaseOrder_NonWethCollateral_WethPnl_TracksNative() public {
        address indexToken = 0x0315441076FF6d3eA09814a2F90a1f980cF03e9e;
        address collateral = makeAddr("collateral");
        vm.deal(address(proxy), 1 ether);
        _mockCreateOrderInfrastructure();
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(
                Market.Props({
                    marketToken: market,
                    indexToken: indexToken,
                    longToken: WRAPPED_NATIVE,
                    shortToken: collateral
                })
            )
        );
        _mockIndexPrice(indexToken);

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, collateral, true);
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));

        assertGt(proxy.activeTokenPosition(address(0)), 0, "native payout token must be NAV-tracked");
    }

    /// @notice Fully non-WETH exposure still tracks native ETH for execution-fee refunds.
    function test_CreateIncreaseOrder_NonWethExposure_TracksNativeForFeeRefunds() public {
        address indexToken = 0x0315441076FF6d3eA09814a2F90a1f980cF03e9e;
        address collateral = makeAddr("collateral");
        vm.deal(address(proxy), 1 ether);
        _mockCreateOrderInfrastructure();
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(
                Market.Props({
                    marketToken: market,
                    indexToken: indexToken,
                    longToken: collateral,
                    shortToken: collateral
                })
            )
        );
        _mockIndexPrice(indexToken);

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, collateral, true);
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));

        assertGt(proxy.activeTokenPosition(address(0)), 0, "native fee refunds must be NAV-tracked");
    }

    /// @notice SPY/USD is priced via the hardcoded fallback feed. When that feed is past
    ///  the 26h staleness bound the index token is unpriced and the increase must revert.
    function test_CreateIncreaseOrder_StaleFallbackIndexToken_Reverts() public {
        address indexToken = 0x0315441076FF6d3eA09814a2F90a1f980cF03e9e; // SPY / USD
        address spyFeed = 0x46306F3795342117721D8DEd50fbcF6DF2b3cc10;
        vm.warp(1_700_000_000);
        vm.deal(address(proxy), 1 ether);

        _mockCreateOrderInfrastructure();

        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(Market.Props({marketToken: market, indexToken: indexToken, longToken: token, shortToken: token}))
        );
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, indexToken, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            spyFeed,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0.5e8), uint256(0), block.timestamp - 27 hours, uint80(1))
        );

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, true);

        vm.expectRevert(abi.encodeWithSelector(IAGmxV2.UnpricedIndexToken.selector, indexToken));
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    /// @notice SPY regression at the exposure gate: fallback feed updated just past its
    ///  24h heartbeat (+25s jitter) but within the 26h bound must NOT block the increase.
    function test_CreateIncreaseOrder_HeartbeatJitterFallbackIndexToken_Succeeds() public {
        address indexToken = 0x0315441076FF6d3eA09814a2F90a1f980cF03e9e; // SPY / USD
        address spyFeed = 0x46306F3795342117721D8DEd50fbcF6DF2b3cc10;
        vm.warp(1_700_000_000);
        vm.deal(address(proxy), 1 ether);

        _mockCreateOrderInfrastructure();

        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(Market.Props({marketToken: market, indexToken: indexToken, longToken: token, shortToken: token}))
        );
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, indexToken, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            spyFeed,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0.5e8), uint256(0), block.timestamp - 24 hours - 25 seconds, uint80(1))
        );

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, true);

        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    /// @notice A short on a market whose longToken has no pool price feed reverts at
    ///  admission: GMX pays funding in both market tokens, so an unpriceable longToken
    ///  would brick NAV once claimable funding accrues.
    function test_CreateIncreaseOrder_ShortFeedlessLongToken_Reverts() public {
        address feedlessLong = makeAddr("feedlessLong");
        proxy.setFeedless(feedlessLong, true);

        _mockCreateOrderInfrastructure();
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(
                Market.Props({
                    marketToken: market,
                    indexToken: feedlessLong,
                    longToken: feedlessLong,
                    shortToken: token
                })
            )
        );

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, false);

        vm.expectRevert(abi.encodeWithSelector(EnumerableSet.TokenPriceFeedDoesNotExist.selector, feedlessLong));
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    /// @notice Mirror case: a long on a market whose shortToken has no pool price feed
    ///  reverts at admission.
    function test_CreateIncreaseOrder_LongFeedlessShortToken_Reverts() public {
        address feedlessShort = makeAddr("feedlessShort");
        proxy.setFeedless(feedlessShort, true);

        _mockCreateOrderInfrastructure();
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, _GMX_DATA_STORE, market),
            abi.encode(
                Market.Props({marketToken: market, indexToken: token, longToken: token, shortToken: feedlessShort})
            )
        );

        IBaseOrderUtils.CreateOrderParams memory params = _buildCreateOrderParams(market, token, true);

        vm.expectRevert(abi.encodeWithSelector(EnumerableSet.TokenPriceFeedDoesNotExist.selector, feedlessShort));
        proxy.exec(abi.encodeWithSelector(IAGmxV2.createOrder.selector, params));
    }

    /// @notice claimFundingFees with a feedless token still reverts in `_trackToken`:
    ///  the pool cannot price the claimed funding, so the claim must not go through.
    function test_ClaimFundingFees_FeedlessToken_Reverts() public {
        address feedless = makeAddr("feedless");
        proxy.setFeedless(feedless, true);

        _mockRouterAuthorized();

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = feedless;

        vm.expectRevert(abi.encodeWithSelector(EnumerableSet.TokenPriceFeedDoesNotExist.selector, feedless));
        proxy.exec(abi.encodeWithSelector(IAGmxV2.claimFundingFees.selector, markets, tokens, address(this)));
    }

    /// @dev Mocks the RoleStore check used by GmxAdapterLib.assertRouterAuthorized.
    function _mockRouterAuthorized() internal {
        vm.mockCall(
            _GMX_ROLE_STORE,
            abi.encodeWithSelector(RoleStore.hasRole.selector, address(GMX_ROUTER), _GMX_CONTROLLER_ROLE),
            abi.encode(true)
        );
    }

    function _mockRouterUnauthorized() internal {
        vm.mockCall(
            _GMX_ROLE_STORE,
            abi.encodeWithSelector(RoleStore.hasRole.selector, address(GMX_ROUTER), _GMX_CONTROLLER_ROLE),
            abi.encode(false)
        );
    }

    function _mockIndexPrice(address indexToken) internal {
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, indexToken, ""),
            abi.encode(
                OracleUtils.ValidatedPrice(
                    indexToken,
                    1e30,
                    1e30,
                    1e30,
                    1e30,
                    block.timestamp,
                    GMX_CHAINLINK_PRICE_FEED
                )
            )
        );
    }

    /// @dev Mocks the GMX DataStore, Reader, Router, OrderHandler and OrderVault calls
    ///  that createOrder needs regardless of the market being tested.
    function _mockCreateOrderInfrastructure() internal {
        address orderHandler = makeAddr("orderHandler");
        address orderVault = makeAddr("orderVault");

        // The ExchangeRouter holds the CONTROLLER role.
        _mockRouterAuthorized();
        // Execution fee reads return zero so the fee is small.
        vm.mockCall(_GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        // The saved callback is already registered and does not need another write.
        vm.mockCall(_GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getAddress.selector), abi.encode(address(proxy)));
        // No existing positions.
        vm.mockCall(
            _GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositions.selector),
            abi.encode(new Position.Props[](0))
        );
        // Pretend the pool already holds enough WETH so the adapter does not need to call deposit().
        vm.mockCall(
            WRAPPED_NATIVE,
            abi.encodeWithSelector(IERC20.balanceOf.selector, address(proxy)),
            abi.encode(uint256(2 ether))
        );
        // Router -> handler -> vault.
        vm.mockCall(
            address(GMX_ROUTER),
            abi.encodeWithSelector(IRouterOrderHandler.orderHandler.selector),
            abi.encode(orderHandler)
        );
        vm.mockCall(
            orderHandler,
            abi.encodeWithSelector(IHandlerOrderVault.orderVault.selector),
            abi.encode(orderVault)
        );
        // createOrder succeeds and the adapter registers a saved callback.
        vm.mockCall(
            address(GMX_ROUTER),
            abi.encodeWithSelector(ExchangeRouter.createOrder.selector),
            abi.encode(bytes32(uint256(1)))
        );
        vm.mockCall(
            address(GMX_ROUTER),
            abi.encodeWithSelector(ExchangeRouter.setSavedCallbackContract.selector),
            abi.encode()
        );
    }
}
