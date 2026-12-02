// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity 0.8.37;

import {WRAPPED_NATIVE, _POSITION_SIZE_IN_USD_KEY, _FLOAT_PRECISION} from "../../contracts/protocol/types/GmxConstants.sol";
import {Constants} from "../../contracts/test/Constants.sol";

import {Test} from "forge-std/Test.sol";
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
import {IPriceFeed} from "gmx-synthetics/oracle/IPriceFeed.sol";
import {GmxAdapterLib} from "../../contracts/protocol/libraries/GmxAdapterLib.sol";
import {GmxClaimableHelpers} from "../../contracts/protocol/types/GmxClaimableHelpers.sol";
import {GmxCallbackLib} from "../../contracts/protocol/libraries/GmxCallbackLib.sol";
import {GmxLib} from "../../contracts/protocol/libraries/GmxLib.sol";
import {AppTokenBalance} from "../../contracts/protocol/types/ExternalApp.sol";

/// @dev Thin harness so GmxLib / GmxAdapterLib internal functions can be called
///      via external calls, enabling vm.expectRevert for functions that may revert.
contract GmxLibHarness {
    function assertPositionLimitNotReached(
        address account,
        address market,
        address collateralToken,
        bool isLong
    ) external view {
        GmxAdapterLib.assertPositionLimitNotReached(account, market, collateralToken, isLong);
    }

    function getGmxPositionBalances(address account) external view returns (AppTokenBalance[] memory) {
        return GmxLib.getGmxPositionBalances(account);
    }

    function computeExecutionFee(bool isIncrease) external view returns (uint256) {
        return GmxAdapterLib.computeExecutionFee(isIncrease);
    }

    function isMarketActive(address account, address market) external view returns (bool) {
        return GmxAdapterLib.isMarketActive(account, market);
    }

    function hasClaimableFundingFees(address account, address market) external view returns (bool) {
        return GmxAdapterLib.hasClaimableFundingFees(account, market);
    }

    function safeGetGmxPrice(address token) external view returns (Price.Props memory) {
        return GmxLib.getGmxPrice(token);
    }

    function isIndexTokenPriced(address token) external view returns (bool) {
        return GmxAdapterLib.isIndexTokenPriced(token);
    }
}

/// @title GmxLibTest
/// @notice Non-fork unit tests for GmxLib internal functions.
/// @dev Uses vm.mockCall on the hardcoded GMX address constants to avoid
///      the forge-coverage + vm.createSelectFork incompatibility that prevents
///      fork tests from recording coverage hits.
contract GmxLibTest is Test {
    GmxLibHarness internal gmxHarness;

    function setUp() public {
        gmxHarness = new GmxLibHarness();
    }

    // =========================================================================
    // GMX hardcoded addresses (private in GmxLib; reproduced here for mocking)
    // =========================================================================
    // GMX hardcoded addresses (private in GmxLib; aliases of the authoritative
    // test constants, reproduced here under short names for mocking)
    address internal constant GMX_READER = Constants.ARB_GMX_READER;
    address internal constant GMX_DATA_STORE = Constants.ARB_GMX_DATA_STORE;
    address internal constant GMX_CHAINLINK_PRICE_FEED = Constants.ARB_GMX_CHAINLINK_PRICE_FEED;

    // Key hashes from GmxLib (reproduced for mock calldata construction)
    bytes32 internal constant KEY_FEE_BASE = keccak256(abi.encode("ESTIMATED_GAS_FEE_BASE_AMOUNT_V2_1"));
    bytes32 internal constant KEY_FEE_PER_ORACLE = keccak256(abi.encode("ESTIMATED_GAS_FEE_PER_ORACLE_PRICE"));
    bytes32 internal constant KEY_FEE_MULTIPLIER = keccak256(abi.encode("ESTIMATED_GAS_FEE_MULTIPLIER_FACTOR"));
    bytes32 internal constant KEY_INCREASE_ORDER_GAS = keccak256(abi.encode("INCREASE_ORDER_GAS_LIMIT"));
    bytes32 internal constant KEY_DECREASE_ORDER_GAS = keccak256(abi.encode("DECREASE_ORDER_GAS_LIMIT"));
    // Matches _POSITION_SIZE_IN_USD_KEY
    bytes32 internal constant POSITION_SIZE_IN_USD_KEY = keccak256(abi.encode("SIZE_IN_USD"));

    // 1e30 — _FLOAT_PRECISION
    uint256 internal constant FLOAT_PRECISION = 1e30;

    // Reused test addresses
    address internal constant POOL = address(0x1000);
    address internal constant MARKET = address(0x2000);
    address internal constant MARKET2 = address(0x2001);
    address internal constant COL_TOKEN = address(0x3000);
    address internal constant INDEX_TOKEN = address(0x4000);
    address internal constant LONG_TOKEN = address(0x5000);
    address internal constant SHORT_TOKEN = address(0x6000);

    // SPY / USD fallback (tokenDecimals = 18, feedDecimals = 8, multiplier = 1e34).
    address internal constant SPY_TOKEN = Constants.ARB_SPY_TOKEN;
    address internal constant SPY_FEED = Constants.ARB_SPY_FALLBACK_FEED;
    uint256 internal constant SPY_MULTIPLIER = 10000000000000000000000000000000000;

    // =========================================================================
    // computeExecutionFee
    // =========================================================================

    /// @notice Increase order fee: base + 3×perOracle + adjusted order gas.
    function test_ComputeExecutionFee_Increase() public {
        uint256 orderGas = 2_000_000;
        uint256 feeBase = 100_000;
        uint256 feePerOracle = 50_000; // 3 oracle prices → 150_000
        uint256 multiplierFactor = 1_100_000_000_000_000_000_000_000_000_000; // 1.1 × 1e30

        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_INCREASE_ORDER_GAS),
            abi.encode(orderGas)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_BASE),
            abi.encode(feeBase)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_PER_ORACLE),
            abi.encode(feePerOracle)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_MULTIPLIER),
            abi.encode(multiplierFactor)
        );

        vm.txGasPrice(1 gwei);
        uint256 fee = GmxAdapterLib.computeExecutionFee(true);

        // baseGasLimit = 100_000 + 3×50_000 = 250_000
        // adjustedGasLimit = 250_000 + (2_000_000 × 1.1) = 250_000 + 2_200_000 = 2_450_000
        uint256 baseGasLimit = feeBase + 3 * feePerOracle;
        uint256 adjustedGasLimit = baseGasLimit + (orderGas * multiplierFactor) / FLOAT_PRECISION;
        assertEq(fee, adjustedGasLimit * 1 gwei);
    }

    function test_ComputeExecutionFee_ExceedsMax_Reverts() public {
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_INCREASE_ORDER_GAS),
            abi.encode(1)
        );
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_BASE), abi.encode(0));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_PER_ORACLE),
            abi.encode(0)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_MULTIPLIER),
            abi.encode(1e30)
        );
        vm.txGasPrice(100_000_000 gwei);

        vm.expectRevert(GmxAdapterLib.ExecutionFeeExceedsMax.selector);
        gmxHarness.computeExecutionFee(true);
    }

    /// @notice Decrease order fee uses KEY_DECREASE_ORDER_GAS.
    function test_ComputeExecutionFee_Decrease() public {
        uint256 orderGas = 1_500_000;
        uint256 feeBase = 80_000;
        uint256 feePerOracle = 40_000;
        uint256 multiplierFactor = 1e30; // 1.0× — no adjustment

        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_DECREASE_ORDER_GAS),
            abi.encode(orderGas)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_BASE),
            abi.encode(feeBase)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_PER_ORACLE),
            abi.encode(feePerOracle)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, KEY_FEE_MULTIPLIER),
            abi.encode(multiplierFactor)
        );

        vm.txGasPrice(2 gwei);
        uint256 fee = GmxAdapterLib.computeExecutionFee(false);

        uint256 baseGasLimit = feeBase + 3 * feePerOracle;
        uint256 adjustedGasLimit = baseGasLimit + ((orderGas + 500_000) * multiplierFactor) / FLOAT_PRECISION;
        assertEq(fee, adjustedGasLimit * 2 gwei);
    }

    // =========================================================================
    // assertPositionLimitNotReached
    // =========================================================================

    /// @notice Fast path: DataStore returns sizeInUsd > 0 → position exists → return early.
    function test_AssertPositionLimitNotReached_FastPath_ExistingPosition() public {
        bool isLong = true;
        bytes32 positionKey = keccak256(abi.encode(POOL, MARKET, COL_TOKEN, isLong));
        bytes32 storageKey = keccak256(abi.encode(positionKey, POSITION_SIZE_IN_USD_KEY));

        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, storageKey),
            abi.encode(uint256(1e30)) // position has size → exists
        );

        // Should not revert. Reader should NOT be called.
        GmxAdapterLib.assertPositionLimitNotReached(POOL, MARKET, COL_TOKEN, isLong);
    }

    /// @notice Slow path: new position, count < 32 → succeeds.
    function test_AssertPositionLimitNotReached_SlowPath_BelowCap() public {
        bool isLong = true;
        bytes32 positionKey = keccak256(abi.encode(POOL, MARKET, COL_TOKEN, isLong));
        bytes32 storageKey = keccak256(abi.encode(positionKey, POSITION_SIZE_IN_USD_KEY));

        // New position — no existing size.
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, storageKey),
            abi.encode(uint256(0))
        );

        // Reader returns 5 positions (< 32 → no revert).
        Position.Props[] memory positions = new Position.Props[](5);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        GmxAdapterLib.assertPositionLimitNotReached(POOL, MARKET, COL_TOKEN, isLong);
    }

    /// @notice Slow path: new position, count == 32 → MaxGmxPositionsReached.
    ///         Uses harness to make an external call so vm.expectRevert works correctly.
    function test_AssertPositionLimitNotReached_SlowPath_AtCap_Reverts() public {
        bool isLong = false;
        bytes32 positionKey = keccak256(abi.encode(POOL, MARKET, COL_TOKEN, isLong));
        bytes32 storageKey = keccak256(abi.encode(positionKey, POSITION_SIZE_IN_USD_KEY));

        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, storageKey),
            abi.encode(uint256(0))
        );

        Position.Props[] memory positions = new Position.Props[](32);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        vm.expectRevert(GmxAdapterLib.MaxGmxPositionsReached.selector);
        gmxHarness.assertPositionLimitNotReached(POOL, MARKET, COL_TOKEN, isLong);
    }

    // =========================================================================
    // getGmxPositionBalances — no positions, no orders
    // =========================================================================

    function test_GetGmxPositionBalances_Empty() public {
        _mockEmptyPositionsAndOrders();
        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 0);
    }

    // =========================================================================
    // getGmxPositionBalances — pending increase orders
    // =========================================================================

    /// @notice Pending order fees retain native ETH for asynchronous native fee refunds.
    function test_GetGmxPositionBalances_OnePendingMarketIncreaseOrder() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](1);
        orders[0].order.numbers.orderType = Order.OrderType.MarketIncrease;
        orders[0].order.addresses.market = MARKET;
        orders[0].order.addresses.initialCollateralToken = COL_TOKEN;
        orders[0].order.numbers.initialCollateralDeltaAmount = 500e6;
        orders[0].order.numbers.executionFee = 0.001 ether;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(_buildMarket()));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 3);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(500e6));
        assertEq(balances[1].token, WRAPPED_NATIVE);
        assertEq(balances[1].amount, int256(0.001 ether));
        assertEq(balances[2].token, address(0));
        assertEq(balances[2].amount, 1);
    }

    /// @notice A pending WETH-collateral order retains native ETH before execution.
    function test_GetGmxPositionBalances_PendingWethOrder_AddsNativeSentinel() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](1);
        orders[0].order.numbers.orderType = Order.OrderType.MarketIncrease;
        orders[0].order.addresses.initialCollateralToken = WRAPPED_NATIVE;
        orders[0].order.numbers.initialCollateralDeltaAmount = 1 ether;
        orders[0].order.numbers.executionFee = 0.001 ether;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 3);
        assertEq(balances[0].token, WRAPPED_NATIVE);
        assertEq(balances[1].token, WRAPPED_NATIVE);
        assertEq(balances[2].token, address(0));
        assertEq(balances[2].amount, 1);
    }

    /// @notice Native retention for a pending order does not require reading its market.
    function test_GetGmxPositionBalances_PendingOrderMarketFailure_AddsNativeSentinel() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](1);
        orders[0].order.numbers.orderType = Order.OrderType.MarketIncrease;
        orders[0].order.addresses.market = MARKET;
        orders[0].order.addresses.initialCollateralToken = COL_TOKEN;
        orders[0].order.numbers.initialCollateralDeltaAmount = 500e6;
        orders[0].order.numbers.executionFee = 0.001 ether;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));
        vm.mockCallRevert(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode("market error"));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 3);
        assertEq(balances[2].token, address(0));
        assertEq(balances[2].amount, 1);
    }

    /// @notice LimitIncrease collateral is counted; MarketDecrease collateral is NOT
    ///  counted (it stays in the open position), but its execution fee IS counted.
    function test_GetGmxPositionBalances_LimitIncrease_And_Decrease_FeeCounted() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](2);
        orders[0].order.numbers.orderType = Order.OrderType.LimitIncrease;
        orders[0].order.addresses.market = MARKET;
        orders[0].order.addresses.initialCollateralToken = COL_TOKEN;
        orders[0].order.numbers.initialCollateralDeltaAmount = 200e6;
        orders[0].order.numbers.executionFee = 0; // no fee entry

        orders[1].order.numbers.orderType = Order.OrderType.MarketDecrease;
        orders[1].order.addresses.market = MARKET;
        orders[1].order.addresses.initialCollateralToken = COL_TOKEN;
        orders[1].order.numbers.initialCollateralDeltaAmount = 999e6; // must be skipped
        orders[1].order.numbers.executionFee = 0.002 ether;

        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(_buildMarket()));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        // LimitIncrease collateral + MarketDecrease execution fee + native sentinel.
        assertEq(balances.length, 3);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(200e6));
        assertEq(balances[1].token, WRAPPED_NATIVE);
        assertEq(balances[1].amount, int256(0.002 ether));
        assertEq(balances[2].token, address(0));
        assertEq(balances[2].amount, 1);
    }

    /// @notice Three orders across two markets share one native sentinel without market reads.
    function test_GetGmxPositionBalances_PendingOrders_AddSingleNativeSentinel() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](3);
        for (uint256 i; i < orders.length; ++i) {
            orders[i].order.numbers.orderType = Order.OrderType.MarketIncrease;
            orders[i].order.addresses.market = i == 2 ? MARKET2 : MARKET;
            orders[i].order.addresses.initialCollateralToken = COL_TOKEN;
            orders[i].order.numbers.initialCollateralDeltaAmount = (i + 1) * 100e6;
            orders[i].order.numbers.executionFee = 0.001 ether;
        }
        orders[2].order.flags.isLong = true;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));

        Market.Props memory firstMarket = _buildMarket();
        Market.Props memory secondMarket = _buildMarket();
        secondMarket.marketToken = MARKET2;
        secondMarket.longToken = WRAPPED_NATIVE;
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET),
            abi.encode(firstMarket)
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET2),
            abi.encode(secondMarket)
        );
        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 7, "three collateral entries, three fees, and one native sentinel");
        assertEq(balances[6].token, address(0));
        assertEq(balances[6].amount, 1);
    }

    /// @notice A pending decrease order contributes only its execution fee.
    function test_GetGmxPositionBalances_DecreaseOrder_FeeCounted() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](1);
        orders[0].order.numbers.orderType = Order.OrderType.MarketDecrease;
        orders[0].order.addresses.market = MARKET;
        orders[0].order.addresses.initialCollateralToken = COL_TOKEN;
        orders[0].order.numbers.initialCollateralDeltaAmount = 500e6; // must be ignored
        orders[0].order.numbers.executionFee = 0.003 ether;

        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(_buildMarket()));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, WRAPPED_NATIVE);
        assertEq(balances[0].amount, int256(0.003 ether));
    }

    /// @notice An increase order with zero collateral but non-zero execution fee still
    ///   contributes the fee to NAV (size-only leverage increase on existing collateral).
    function test_GetGmxPositionBalances_ZeroCollateral_FeeStillCounted() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](1);
        orders[0].order.numbers.orderType = Order.OrderType.MarketIncrease;
        orders[0].order.addresses.market = MARKET;
        orders[0].order.addresses.initialCollateralToken = COL_TOKEN;
        orders[0].order.numbers.initialCollateralDeltaAmount = 0; // size-only increase
        orders[0].order.numbers.executionFee = 0.001 ether;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(_buildMarket()));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        // Return the execution fee and native sentinel, but no collateral entry.
        assertEq(balances.length, 2);
        assertEq(balances[0].token, WRAPPED_NATIVE);
        assertEq(balances[0].amount, int256(0.001 ether));
    }

    /// @notice getAccountOrders reverts → _getPendingOrderBalances returns empty.
    function test_GetGmxPositionBalances_OrdersRevert_ReturnsEmpty() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));
        vm.mockCallRevert(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountOrders.selector),
            abi.encode("order error")
        );

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 0);
    }

    // =========================================================================
    // getGmxPositionBalances — executed positions: full PnL accounting
    // =========================================================================

    /// @notice Positive PnL → net collateral > collateral.
    function test_GetGmxPositionBalances_OnePosition_PositivePnl() public {
        _mockOnePosition(
            COL_TOKEN,
            1000e6, // collateralAmount
            100e30, // basePnlUsd +$100 in 1e30
            int256(0), // totalImpactUsd
            Price.Props({min: 1e24, max: 1e24}), // col price $1 per unit
            10e6, // totalCostAmount
            0, // claimableLong
            0 // claimableShort
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        // net = 1000e6 + 100e30/1e24 + 0 - 10e6 = 1000e6 + 100e6 - 10e6 = 1090e6
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(1090e6));
    }

    /// @notice WETH-collateral positions retain the native sentinel for keeper-created unwraps.
    function test_GetGmxPositionBalances_WethPosition_AddsNativeSentinel() public {
        _mockOnePosition(WRAPPED_NATIVE, 1000e6, 100e30, int256(0), Price.Props({min: 1e24, max: 1e24}), 10e6, 0, 0);
        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, WRAPPED_NATIVE);
        assertEq(balances[1].token, address(0));
        assertEq(balances[1].amount, 1);
    }

    /// @notice Non-WETH positions retain native ETH for future execution-fee refunds.
    function test_GetGmxPositionBalances_NonWethPosition_AddsNativeSentinel() public {
        _mockOnePosition(COL_TOKEN, 1000e6, 100e30, int256(0), Price.Props({min: 1e24, max: 1e24}), 10e6, 0, 0);
        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[1].token, address(0));
        assertEq(balances[1].amount, 1);
    }

    /// @notice WETH directional PnL can be paid separately from non-WETH collateral.
    function test_GetGmxPositionBalances_NonWethCollateral_WethPnl_AddsNativeSentinel() public {
        _mockOnePositionWithIndexPrice(true, 1000e6, 0, _defaultPrice());

        Market.Props memory mktData = _buildMarket();
        mktData.longToken = WRAPPED_NATIVE;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(mktData));
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, WRAPPED_NATIVE, ""),
            abi.encode(_defaultPrice())
        );
        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[1].token, address(0));
        assertEq(balances[1].amount, 1);
    }

    /// @notice Negative PnL capped so net is still positive.
    function test_GetGmxPositionBalances_OnePosition_NegativePnl_NetPositive() public {
        _mockOnePosition(
            COL_TOKEN,
            1000e6,
            -50e30, // -$50 PnL (50e6 USDC loss « collateral)
            int256(0),
            Price.Props({min: 1e24, max: 1e24}),
            10e6,
            0,
            0
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        // net = 1000e6 - ceil(50e30/1e24) - 10e6 = 1000e6 - 50e6 - 10e6 = 940e6
        assertEq(balances.length, 2);
        assertEq(balances[0].amount, int256(940e6));
    }

    /// @notice Negative net collateral is clamped to a dust sentinel so the app cannot be purged.
    function test_GetGmxPositionBalances_OnePosition_NegativeNet_KeepsDustBalance() public {
        _mockOnePosition(
            COL_TOKEN,
            100e6,
            -200e30, // -$200 loss > collateral → negative net liability
            int256(0),
            Price.Props({min: 1e24, max: 1e24}),
            50e6,
            0,
            0
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].amount, 1);
    }

    /// @notice Claimable funding fees appear as separate entries.
    function test_GetGmxPositionBalances_FundingFees() public {
        _mockOnePosition(
            COL_TOKEN,
            1000e6,
            int256(0), // no PnL
            int256(0),
            Price.Props({min: 1e24, max: 1e24}),
            5e6,
            50e18, // 50 LONG_TOKEN claimable
            100e6 // 100 SHORT_TOKEN claimable
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        // Net collateral + long funding fee + short funding fee + native sentinel.
        assertEq(balances.length, 4);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(995e6)); // 1000e6 - 5e6
        assertEq(balances[1].token, LONG_TOKEN);
        assertEq(balances[1].amount, int256(50e18));
        assertEq(balances[2].token, SHORT_TOKEN);
        assertEq(balances[2].amount, int256(100e6));
    }

    /// @notice Positive price impact increases net collateral.
    function test_GetGmxPositionBalances_PositivePriceImpact() public {
        _mockOnePosition(
            COL_TOKEN,
            1000e6,
            int256(0),
            int256(50e30), // +$50 impact → +50e6 net
            Price.Props({min: 1e24, max: 1e24}),
            0,
            0,
            0
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].amount, int256(1050e6));
    }

    /// @notice Negative price impact decreases net collateral (ceiling division).
    function test_GetGmxPositionBalances_NegativePriceImpact() public {
        _mockOnePosition(
            COL_TOKEN,
            1000e6,
            int256(0),
            -int256(30e30), // -$30 impact → -30e6 net (1e24 price → 1:1)
            Price.Props({min: 1e24, max: 1e24}),
            0,
            0,
            0
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].amount, int256(970e6));
    }

    /// @notice A zero collateralTokenPrice uses the collateral-only approximation.
    function test_GetGmxPositionBalances_ZeroCollateralPrice_UsesCollateralOnlyFallback() public {
        _mockOnePosition(
            COL_TOKEN,
            500e6,
            int256(200e30), // would be +200e6 at 1e24, but price is zero
            int256(50e30), // would be +50e6 at 1e24, but price is zero
            Price.Props({min: 0, max: 0}), // zeroed price — guard must fire
            0,
            0,
            0
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        // The zero-price guard excludes PnL and retains collateral.
        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].amount, int256(500e6));
    }

    /// @notice Zero index token price, healthy collateral (USDC-like), short position:
    ///  GMX's reader has no zero-price validation and fabricates a +100% basePnlUsd.
    ///  The phantom gain must be excluded — the position is valued collateral-only.
    function test_GetGmxPositionBalances_ZeroIndexPrice_Short_FabricatedGain_Excluded() public {
        uint256 collateralAmount = 1000e6;
        _mockOnePositionWithIndexPrice(
            false,
            collateralAmount,
            int256(100e30),
            OracleUtils.ValidatedPrice(address(0), 0, 0, 0, 0, 0, address(0))
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(collateralAmount));
    }

    /// @notice Zero index token price, healthy collateral, long position: the reader
    ///  fabricates a -100% basePnlUsd. The phantom loss must be excluded so the
    ///  position is not undervalued — valued collateral-only.
    function test_GetGmxPositionBalances_ZeroIndexPrice_Long_FabricatedLoss_Excluded() public {
        uint256 collateralAmount = 1000e6;
        _mockOnePositionWithIndexPrice(
            true,
            collateralAmount,
            -int256(100e30),
            OracleUtils.ValidatedPrice(address(0), 0, 0, 0, 0, 0, address(0))
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(collateralAmount));
    }

    /// @notice Zero max side of the collateralTokenPrice (min side healthy) fires the
    ///  `colPrice.max == 0` operand of the guard — the position is valued collateral-only,
    ///  with unrealized PnL and price impact excluded (they would divide by zero otherwise).
    function test_GetGmxPositionBalances_ColPriceMaxZero_UsesCollateralOnlyFallback() public {
        _mockOnePosition(
            COL_TOKEN,
            500e6,
            int256(200e30), // would be +200e6 at 1e24, but the guard must fire first
            int256(50e30), // would be +50e6 at 1e24, but the guard must fire first
            Price.Props({min: 1e24, max: 0}), // min healthy, max zeroed
            0,
            0,
            0
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(500e6));
    }

    /// @notice Zero max side of the index token price (min side healthy, collateral healthy)
    ///  fires the `indexPrice.max == 0` operand of the guard — the position is valued
    ///  valued collateral-only, with unrealized PnL excluded.
    function test_GetGmxPositionBalances_IndexPriceMaxZero_UsesCollateralOnlyFallback() public {
        uint256 collateralAmount = 1000e6;
        // isLong = false with a fabricated +100% basePnlUsd; a healthy min with zero max
        // must still trigger the guard via the indexPrice.max operand.
        _mockOnePositionWithIndexPrice(
            false,
            collateralAmount,
            int256(100e30),
            OracleUtils.ValidatedPrice(address(0), 1e24, 0, 0, 0, 0, address(0))
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(collateralAmount));
    }

    /// @notice _fetchPositionInfos try/catch fallback: Reader reverts → valued collateral-only.
    function test_GetGmxPositionBalances_PositionInfoListReverts_UsesCollateralOnlyFallback() public {
        // One position in the raw list
        Position.Props[] memory positions = new Position.Props[](1);
        positions[0].addresses.collateralToken = COL_TOKEN;
        positions[0].addresses.market = MARKET;
        positions[0].numbers.collateralAmount = 777e6;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        Market.Props memory mktData = _buildMarket();
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(mktData));

        OracleUtils.ValidatedPrice memory price = _defaultPrice();
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector),
            abi.encode(price)
        );

        // getAccountPositionInfoList reverts → collateral-only fallback
        vm.mockCallRevert(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode("oracle timeout")
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = gmxHarness.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(777e6));
    }

    /// @notice An empty info list with open positions degrades to collateral-only balances.
    function test_GetGmxPositionBalances_EmptyPositionInfoList_UsesCollateralOnlyFallback() public {
        Position.Props[] memory positions = new Position.Props[](1);
        positions[0].addresses.collateralToken = COL_TOKEN;
        positions[0].addresses.market = MARKET;
        positions[0].numbers.collateralAmount = 777e6;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        Market.Props memory mktData = _buildMarket();
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(mktData));

        OracleUtils.ValidatedPrice memory price = _defaultPrice();
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector),
            abi.encode(price)
        );

        ReaderPositionUtils.PositionInfo[] memory emptyInfos = new ReaderPositionUtils.PositionInfo[](0);
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(emptyInfos)
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = gmxHarness.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(777e6));
    }

    /// @notice _safeGetGmxPrice catch branch: Chainlink reverts → zero price →
    ///         prices passed to getAccountPositionInfoList are zero →
    ///         that call also reverts → collateral-only fallback.
    function test_GetGmxPositionBalances_ChainlinkReverts_ZeroPrice_UsesCollateralOnlyFallback() public {
        Position.Props[] memory positions = new Position.Props[](1);
        positions[0].addresses.collateralToken = COL_TOKEN;
        positions[0].addresses.market = MARKET;
        positions[0].numbers.collateralAmount = 500e6;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        Market.Props memory mktData = _buildMarket();
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(mktData));

        // Chainlink reverts → _safeGetGmxPrice returns zero Price.Props
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector),
            abi.encode("chainlink down")
        );

        // With zero prices, getAccountPositionInfoList will revert
        vm.mockCallRevert(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode("revert with zero prices")
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = gmxHarness.getGmxPositionBalances(POOL);
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(500e6));
    }

    /// @notice _ceilDiv edge case: a == 0 → returns 0.
    ///         Covered indirectly via zero-PnL position (floor(0/price) = 0).
    function test_GetGmxPositionBalances_ZeroPnl_CeilDivZeroNumerator() public {
        _mockOnePosition(COL_TOKEN, 1000e6, int256(0), int256(0), Price.Props({min: 1e24, max: 1e24}), 0, 0, 0);

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        // net = 1000e6 + 0 + 0 - 0 = 1000e6
        assertEq(balances.length, 2);
        assertEq(balances[0].amount, int256(1000e6));
    }

    // =========================================================================
    // Internal helpers
    // =========================================================================

    /// @dev Mocks both getAccountPositions and getAccountOrders to return empty arrays.
    function _mockEmptyPositionsAndOrders() internal {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));
        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));
    }

    /// @dev Mocks the full executed-position call chain for a single position.
    function _mockOnePosition(
        address colToken,
        uint256 collateralAmount,
        int256 basePnlUsd,
        int256 totalImpactUsd,
        Price.Props memory colPrice,
        uint256 totalCostAmount,
        uint256 claimableLong,
        uint256 claimableShort
    ) internal {
        // 1 – getAccountPositions
        Position.Props[] memory positions = new Position.Props[](1);
        positions[0].addresses.collateralToken = colToken;
        positions[0].addresses.market = MARKET;
        positions[0].numbers.collateralAmount = collateralAmount;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        // 2 – getMarket
        Market.Props memory mktData = _buildMarket();
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(mktData));

        // 3 – Chainlink prices (same for all tokens in this helper)
        OracleUtils.ValidatedPrice memory price = _defaultPrice();
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector),
            abi.encode(price)
        );

        // 4 – getAccountPositionInfoList
        ReaderPositionUtils.PositionInfo[] memory posInfos = new ReaderPositionUtils.PositionInfo[](1);
        posInfos[0].position.addresses.collateralToken = colToken;
        posInfos[0].position.numbers.collateralAmount = collateralAmount;
        posInfos[0].basePnlUsd = basePnlUsd;
        posInfos[0].fees.collateralTokenPrice = colPrice;
        posInfos[0].fees.totalCostAmount = totalCostAmount;
        posInfos[0].executionPriceResult.totalImpactUsd = totalImpactUsd;
        posInfos[0].fees.funding.claimableLongTokenAmount = claimableLong;
        posInfos[0].fees.funding.claimableShortTokenAmount = claimableShort;
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(posInfos)
        );
    }

    /// @dev Same as `_mockOnePosition` but sets an arbitrary index token price (per-token
    ///  Chainlink mock, min and max independently) and the position direction;
    ///  collateral price stays healthy.
    function _mockOnePositionWithIndexPrice(
        bool isLong,
        uint256 collateralAmount,
        int256 basePnlUsd,
        OracleUtils.ValidatedPrice memory indexPrice
    ) internal {
        // 1 – getAccountPositions
        Position.Props[] memory positions = new Position.Props[](1);
        positions[0].addresses.collateralToken = COL_TOKEN;
        positions[0].addresses.market = MARKET;
        positions[0].numbers.collateralAmount = collateralAmount;
        positions[0].flags.isLong = isLong;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        // 2 – getMarket
        Market.Props memory mktData = _buildMarket();
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(mktData));

        // 3 – Chainlink prices: given price for the index token, default for long/short tokens
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, INDEX_TOKEN, ""),
            abi.encode(indexPrice)
        );
        OracleUtils.ValidatedPrice memory price = _defaultPrice();
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, LONG_TOKEN, ""),
            abi.encode(price)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SHORT_TOKEN, ""),
            abi.encode(price)
        );

        // 4 – getAccountPositionInfoList
        ReaderPositionUtils.PositionInfo[] memory posInfos = new ReaderPositionUtils.PositionInfo[](1);
        posInfos[0].position = positions[0];
        posInfos[0].basePnlUsd = basePnlUsd;
        posInfos[0].fees.collateralTokenPrice = Price.Props({min: 1e24, max: 1e24});
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(posInfos)
        );
    }

    function _buildMarket() internal pure returns (Market.Props memory mkt) {
        mkt.marketToken = MARKET;
        mkt.indexToken = INDEX_TOKEN;
        mkt.longToken = LONG_TOKEN;
        mkt.shortToken = SHORT_TOKEN;
    }

    function _defaultPrice() internal pure returns (OracleUtils.ValidatedPrice memory price) {
        price.min = 1e24;
        price.max = 1e24;
    }

    // =========================================================================
    // Deduplication of market/price reads
    // =========================================================================

    /// @notice When multiple positions share the same market, GmxLib must query
    ///  `getMarket` only once and fetch each unique token price only once.
    function test_GetGmxPositionBalances_DeduplicatesMarketAndPriceReads() public {
        // 3 positions in the same market.
        Position.Props[] memory positions = new Position.Props[](3);
        for (uint256 i; i < 3; ++i) {
            positions[i].addresses.collateralToken = COL_TOKEN;
            positions[i].addresses.market = MARKET;
        }
        positions[0].numbers.collateralAmount = 100e6;
        positions[1].numbers.collateralAmount = 200e6;
        positions[2].numbers.collateralAmount = 300e6;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        Market.Props memory mktData = _buildMarket();
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET),
            abi.encode(mktData)
        );

        // Mock prices per unique token.
        OracleUtils.ValidatedPrice memory price = _defaultPrice();
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, INDEX_TOKEN, ""),
            abi.encode(price)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, LONG_TOKEN, ""),
            abi.encode(price)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SHORT_TOKEN, ""),
            abi.encode(price)
        );

        // Assert exactly one getMarket call and one price call per unique token.
        vm.expectCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET), 1);
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, INDEX_TOKEN, ""),
            1
        );
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, LONG_TOKEN, ""),
            1
        );
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SHORT_TOKEN, ""),
            1
        );

        // Return 3 fake position infos.
        ReaderPositionUtils.PositionInfo[] memory posInfos = new ReaderPositionUtils.PositionInfo[](3);
        for (uint256 i; i < 3; ++i) {
            posInfos[i].position = positions[i];
            posInfos[i].fees.collateralTokenPrice = Price.Props({min: 1e24, max: 1e24});
        }
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(posInfos)
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 4);
        assertEq(balances[0].amount, int256(100e6));
        assertEq(balances[1].amount, int256(200e6));
        assertEq(balances[2].amount, int256(300e6));
        assertEq(balances[3].token, address(0));
        assertEq(balances[3].amount, 1);
    }

    /// @notice When two positions are in different markets that share a token,
    ///  the shared token price is fetched only once.
    function test_GetGmxPositionBalances_DeduplicatesTokenPriceAcrossMarkets() public {
        address marketA = MARKET;
        address marketB = address(0x2100);
        address indexTokenB = address(0x7000);
        address longTokenB = address(0x8000);

        Position.Props[] memory positions = new Position.Props[](2);
        positions[0].addresses.collateralToken = COL_TOKEN;
        positions[0].addresses.market = marketA;
        positions[0].numbers.collateralAmount = 100e6;
        positions[1].addresses.collateralToken = COL_TOKEN;
        positions[1].addresses.market = marketB;
        positions[1].numbers.collateralAmount = 200e6;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        Market.Props memory mktDataA = _buildMarket();
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, marketA),
            abi.encode(mktDataA)
        );

        Market.Props memory mktDataB = Market.Props({
            marketToken: marketB,
            indexToken: indexTokenB,
            longToken: longTokenB,
            shortToken: SHORT_TOKEN
        });
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, marketB),
            abi.encode(mktDataB)
        );

        // Mock prices for all unique tokens (SHORT_TOKEN is shared).
        OracleUtils.ValidatedPrice memory price = _defaultPrice();
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, INDEX_TOKEN, ""),
            abi.encode(price)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, LONG_TOKEN, ""),
            abi.encode(price)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SHORT_TOKEN, ""),
            abi.encode(price)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, indexTokenB, ""),
            abi.encode(price)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, longTokenB, ""),
            abi.encode(price)
        );

        // Assert exactly one getMarket call per market and one price call per unique token.
        vm.expectCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, marketA), 1);
        vm.expectCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, marketB), 1);
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, INDEX_TOKEN, ""),
            1
        );
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, LONG_TOKEN, ""),
            1
        );
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SHORT_TOKEN, ""),
            1
        );
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, indexTokenB, ""),
            1
        );
        vm.expectCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, longTokenB, ""),
            1
        );

        ReaderPositionUtils.PositionInfo[] memory posInfos = new ReaderPositionUtils.PositionInfo[](2);
        posInfos[0].position = positions[0];
        posInfos[0].fees.collateralTokenPrice = Price.Props({min: 1e24, max: 1e24});
        posInfos[1].position = positions[1];
        posInfos[1].fees.collateralTokenPrice = Price.Props({min: 1e24, max: 1e24});
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(posInfos)
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 3);
        assertEq(balances[0].amount, int256(100e6));
        assertEq(balances[1].amount, int256(200e6));
        assertEq(balances[2].token, address(0));
        assertEq(balances[2].amount, 1);
    }

    // =========================================================================
    // getMarketTokens
    // =========================================================================

    /// @notice The market tokens are the longToken and shortToken of the market.
    function test_GetMarketTokens_ReturnsLongAndShortToken() public {
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET),
            abi.encode(_buildMarket())
        );

        (address longToken, address shortToken) = GmxAdapterLib.getMarketTokens(MARKET);
        assertEq(longToken, LONG_TOKEN, "long token mismatch");
        assertEq(shortToken, SHORT_TOKEN, "short token mismatch");
    }

    /// @notice Verifies that claimable funding fees and collateral rebates recorded by
    ///  the GMX callback extension are included in the returned balances.
    function test_GetGmxPositionBalances_CallbackBalances() public {
        address market = MARKET;
        address token = COL_TOKEN;
        uint256 timeKey = 123;
        uint256 fundingAmount = 0.1 ether;
        uint256 collateralAmount = 0.2 ether;

        bytes32 collateralAmountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, address(this))
        );
        bytes32 fundingKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_FUNDING_AMOUNT_KEY, market, token, address(this))
        );

        // Populate the callback storage in this test contract.
        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        bytes32 marketKey = bytes32(uint256(uint160(market)));
        cb.trackedMarkets.values.push(marketKey);
        cb.trackedMarkets.positions[marketKey] = 1;
        cb.claimableCollateralKeys.values.push(collateralAmountKey);
        cb.claimableCollateralKeys.positions[collateralAmountKey] = 1;
        cb.claimableCollateralInfo[collateralAmountKey] = GmxCallbackLib.ClaimableCollateralInfo({
            token: token,
            market: market,
            timeKey: timeKey
        });

        // Mock the GMX Reader/DataStore calls used by the callback-balance branch.
        // Default all DataStore reads to 0; specific keys are overridden below.
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));

        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, market),
            abi.encode(Market.Props({marketToken: market, indexToken: token, longToken: token, shortToken: token}))
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositions.selector),
            abi.encode(new Position.Props[](0))
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountOrders.selector),
            abi.encode(new ReaderUtils.OrderInfo[](0))
        );

        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, fundingKey),
            abi.encode(fundingAmount)
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, collateralAmountKey),
            abi.encode(collateralAmount)
        );

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(address(this));
        assertEq(balances.length, 2);
        assertEq(balances[0].token, token);
        assertEq(balances[0].amount, int256(fundingAmount));
        assertEq(balances[1].token, token);
        assertEq(balances[1].amount, int256(collateralAmount));
    }

    /// @notice Ordinary unvested collateral contributes its remaining raw value until GMX applies a reduction.
    function test_GetGmxPositionBalances_UnvestedCollateral_ValuesRemainingAmountUntilReduction() public {
        uint256 timeKey = 123;
        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, MARKET, COL_TOKEN, timeKey, address(this))
        );
        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        cb.claimableCollateralKeys.values.push(amountKey);
        cb.claimableCollateralKeys.positions[amountKey] = 1;
        cb.claimableCollateralInfo[amountKey] = GmxCallbackLib.ClaimableCollateralInfo({
            token: COL_TOKEN,
            market: MARKET,
            timeKey: timeKey
        });

        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, amountKey),
            abi.encode(uint256(1000))
        );
        bytes32 claimedKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMED_COLLATERAL_AMOUNT_KEY, MARKET, COL_TOKEN, timeKey, address(this))
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, claimedKey),
            abi.encode(uint256(250))
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY),
            abi.encode(uint256(1))
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositions.selector),
            abi.encode(new Position.Props[](0))
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountOrders.selector),
            abi.encode(new ReaderUtils.OrderInfo[](0))
        );

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(address(this));
        assertEq(balances.length, 1);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, 750, "NAV must include the unclaimed rebate during vesting");

        bytes32 reductionKey = keccak256(
            abi.encode(
                GmxCallbackLib.CLAIMABLE_COLLATERAL_REDUCTION_FACTOR_KEY,
                MARKET,
                COL_TOKEN,
                timeKey,
                address(this)
            )
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, reductionKey),
            abi.encode(uint256(1e30))
        );

        balances = GmxLib.getGmxPositionBalances(address(this));
        assertEq(balances.length, 0, "a late reduction must immediately replace the optimistic NAV amount");
    }

    /// @notice Open-position funding fees (from PositionInfo) and post-update claimable funding
    ///  (from DataStore) are independent values and must both be returned without double-counting.
    function test_GetGmxPositionBalances_OpenPositionAndCallbackFunding_NotDoubleCounted() public {
        uint256 positionFunding = 0.05 ether;
        uint256 dataStoreFunding = 0.07 ether;

        // Open position still accruing funding since its last update.
        _mockOnePosition(COL_TOKEN, 0, 0, 0, Price.Props({min: 1e24, max: 1e24}), 0, positionFunding, 0);

        // Same market was previously touched by a decrease/liquidation callback, so it is
        // tracked and has a separate claimable funding balance already credited in DataStore.
        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        bytes32 marketKey = bytes32(uint256(uint160(MARKET)));
        cb.trackedMarkets.values.push(marketKey);
        cb.trackedMarkets.positions[marketKey] = 1;

        bytes32 fundingKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_FUNDING_AMOUNT_KEY, MARKET, LONG_TOKEN, address(this))
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, fundingKey),
            abi.encode(dataStoreFunding)
        );
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(address(this));

        assertEq(balances.length, 3);
        assertEq(balances[0].token, LONG_TOKEN);
        assertEq(balances[0].amount, int256(positionFunding));
        assertEq(balances[1].token, LONG_TOKEN);
        assertEq(balances[1].amount, int256(dataStoreFunding));
        assertEq(balances[2].token, address(0));
        assertEq(balances[2].amount, 1);
    }

    // =========================================================================
    // New view helpers: isMarketActive / hasClaimableFundingFees /
    // claimableCollateralAmount
    // =========================================================================

    function test_IsMarketActive_True() public {
        Position.Props[] memory positions = new Position.Props[](1);
        positions[0].addresses.market = MARKET;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        assertTrue(gmxHarness.isMarketActive(POOL, MARKET));
    }

    function test_IsMarketActive_False() public {
        Position.Props[] memory positions = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        assertFalse(gmxHarness.isMarketActive(POOL, MARKET));
    }

    function test_HasClaimableFundingFees_LongToken() public {
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET),
            abi.encode(_buildMarket())
        );

        bytes32 fundingKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_FUNDING_AMOUNT_KEY, MARKET, LONG_TOKEN, POOL)
        );
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, fundingKey),
            abi.encode(uint256(1))
        );

        assertTrue(gmxHarness.hasClaimableFundingFees(POOL, MARKET));
    }

    function test_HasClaimableFundingFees_ShortToken() public {
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET),
            abi.encode(_buildMarket())
        );

        bytes32 fundingKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_FUNDING_AMOUNT_KEY, MARKET, SHORT_TOKEN, POOL)
        );
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, fundingKey),
            abi.encode(uint256(1))
        );

        assertTrue(gmxHarness.hasClaimableFundingFees(POOL, MARKET));
    }

    function test_HasClaimableFundingFees_None() public {
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, MARKET),
            abi.encode(_buildMarket())
        );
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));

        assertFalse(gmxHarness.hasClaimableFundingFees(POOL, MARKET));
    }

    function test_ClaimableCollateralAmount_NoInfo_ReturnsZero() public view {
        bytes32 amountKey = keccak256(abi.encode("amountKey", MARKET, COL_TOKEN, uint256(1), POOL));
        assertEq(GmxAdapterLib.claimableCollateralAmount(amountKey, POOL), 0);
    }

    function test_ClaimableCollateralAmount_WithInfo_NoDelay() public {
        address market = MARKET;
        address token = COL_TOKEN;
        uint256 timeKey = 1;
        uint256 amount = 0.5 ether;

        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, address(this))
        );

        // Store metadata in this test contract.
        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        cb.claimableCollateralInfo[amountKey] = GmxCallbackLib.ClaimableCollateralInfo({
            token: token,
            market: market,
            timeKey: timeKey
        });

        // Default everything to 0, then override the specific reads needed.
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector, amountKey), abi.encode(amount));

        assertEq(GmxAdapterLib.claimableCollateralAmount(amountKey, address(this)), amount);
    }

    /// @notice When factor <= reduction, the final factor is clamped to 0.
    function test_ClaimableCollateralAmount_FactorNotGreaterThanReduction() public {
        address market = MARKET;
        address token = COL_TOKEN;
        uint256 timeKey = 1;
        uint256 amount = 0.5 ether;

        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, address(this))
        );
        bytes32 factorKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_FACTOR_KEY, market, token, timeKey, address(this))
        );
        bytes32 reductionKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_REDUCTION_FACTOR_KEY, market, token, timeKey, address(this))
        );

        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        cb.claimableCollateralInfo[amountKey] = GmxCallbackLib.ClaimableCollateralInfo({
            token: token,
            market: market,
            timeKey: timeKey
        });

        // factor (10) <= reduction (20) -> clamped to 0 -> claimable = 0.
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector, amountKey), abi.encode(amount));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, factorKey),
            abi.encode(uint256(10))
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, reductionKey),
            abi.encode(uint256(20))
        );

        assertEq(GmxAdapterLib.claimableCollateralAmount(amountKey, address(this)), 0);
    }

    function test_UnvestedCollateral_FullyClaimed_ReturnsZero() public {
        uint256 timeKey = block.timestamp + 1;
        uint256 amount = 0.5 ether;
        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, MARKET, COL_TOKEN, timeKey, address(this))
        );
        bytes32 claimedKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMED_COLLATERAL_AMOUNT_KEY, MARKET, COL_TOKEN, timeKey, address(this))
        );

        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        cb.claimableCollateralInfo[amountKey] = GmxCallbackLib.ClaimableCollateralInfo({
            token: COL_TOKEN,
            market: MARKET,
            timeKey: timeKey
        });

        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector, amountKey), abi.encode(amount));
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector, claimedKey), abi.encode(amount));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY),
            abi.encode(uint256(1))
        );

        GmxClaimableHelpers.ClaimableCollateralStatus memory status = GmxClaimableHelpers.getClaimableCollateralAmount(
            amountKey,
            cb.claimableCollateralInfo[amountKey],
            address(this)
        );
        assertEq(status.amount, 0);
        assertEq(status.navAmount, 0);
        assertFalse(status.hasPending);
    }

    /// @notice If GMX increases CLAIMABLE_COLLATERAL_TIME_DIVISOR after the timeKey
    ///  is recorded, the raw subtraction can underflow. The library must keep the bucket
    ///  unvested without reverting: zero claimable now, with its raw value retained in NAV.
    function test_ClaimableCollateralAmount_DivisorIncrease_DoesNotUnderflow() public {
        address market = MARKET;
        address token = COL_TOKEN;
        uint256 timeKey = block.timestamp + 1;
        uint256 amount = 0.5 ether;

        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, address(this))
        );

        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        cb.claimableCollateralInfo[amountKey] = GmxCallbackLib.ClaimableCollateralInfo({
            token: token,
            market: market,
            timeKey: timeKey
        });

        // Default all reads to 0 (factor/reduction/claimed/delay are 0).
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector, amountKey), abi.encode(amount));
        // timeKey * divisor is now > block.timestamp, which would underflow without saturation.
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY),
            abi.encode(uint256(1))
        );

        GmxClaimableHelpers.ClaimableCollateralStatus memory status = GmxClaimableHelpers.getClaimableCollateralAmount(
            amountKey,
            cb.claimableCollateralInfo[amountKey],
            address(this)
        );
        assertEq(status.amount, 0, "the postponed bucket must not be claimable now");
        assertEq(status.navAmount, amount, "the postponed bucket must retain its raw NAV value");
        assertTrue(status.hasPending);
    }

    /// @notice Callback-recorded funding fees on the short token are also returned.
    function test_GetGmxPositionBalances_CallbackBalances_ShortTokenFunding() public {
        address market = MARKET;
        address token = SHORT_TOKEN;
        uint256 fundingAmount = 0.1 ether;

        bytes32 fundingKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_FUNDING_AMOUNT_KEY, market, token, address(this))
        );

        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        bytes32 marketKey = bytes32(uint256(uint160(market)));
        cb.trackedMarkets.values.push(marketKey);
        cb.trackedMarkets.positions[marketKey] = 1;

        vm.mockCall(GMX_DATA_STORE, abi.encodeWithSelector(DataStore.getUint.selector), abi.encode(uint256(0)));
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, market),
            abi.encode(
                Market.Props({marketToken: market, indexToken: INDEX_TOKEN, longToken: LONG_TOKEN, shortToken: token})
            )
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositions.selector),
            abi.encode(new Position.Props[](0))
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountOrders.selector),
            abi.encode(new ReaderUtils.OrderInfo[](0))
        );
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, fundingKey),
            abi.encode(fundingAmount)
        );

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(address(this));
        assertEq(balances.length, 1);
        assertEq(balances[0].token, token);
        assertEq(balances[0].amount, int256(fundingAmount));
    }

    /// @notice If getMarket reverts while iterating callback-recorded markets,
    ///  the loop must continue instead of reverting.
    function test_GetGmxPositionBalances_CallbackMarketRevert_SkipsMarket() public {
        address market = MARKET;
        bytes32 marketKey = bytes32(uint256(uint160(market)));
        GmxCallbackLib.GmxCallbackSlot storage cb = GmxCallbackLib.gmxCallbackData();
        cb.trackedMarkets.values.push(marketKey);
        cb.trackedMarkets.positions[marketKey] = 1;

        vm.mockCallRevert(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, market),
            abi.encode("market revert")
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositions.selector),
            abi.encode(new Position.Props[](0))
        );
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountOrders.selector),
            abi.encode(new ReaderUtils.OrderInfo[](0))
        );

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(address(this));
        assertEq(balances.length, 0);
    }

    // =========================================================================
    // Fallback price feeds for GMX Data Stream index tokens
    // =========================================================================

    function test_SafeGetGmxPrice_Fallback_SPY() public {
        uint256 answer = 0.5e8; // $0.50, 8 decimals
        uint256 expected = (answer * SPY_MULTIPLIER) / FLOAT_PRECISION;

        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SPY_TOKEN, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            SPY_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(answer), uint256(0), block.timestamp, uint80(1))
        );

        Price.Props memory price = gmxHarness.safeGetGmxPrice(SPY_TOKEN);
        assertEq(price.min, expected);
        assertEq(price.max, expected);
    }

    function test_SafeGetGmxPrice_Fallback_Stale() public {
        vm.warp(block.timestamp + 28 hours);

        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SPY_TOKEN, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            SPY_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0.5e8), uint256(0), block.timestamp - 27 hours, uint80(1))
        );

        Price.Props memory price = gmxHarness.safeGetGmxPrice(SPY_TOKEN);
        assertEq(price.min, 0);
        assertEq(price.max, 0);
    }

    function test_SafeGetGmxPrice_Fallback_InvalidAnswer() public {
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SPY_TOKEN, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            SPY_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), uint256(0), block.timestamp, uint80(1))
        );

        Price.Props memory price = gmxHarness.safeGetGmxPrice(SPY_TOKEN);
        assertEq(price.min, 0);
        assertEq(price.max, 0);
    }

    function test_SafeGetGmxPrice_Provider() public {
        address token = COL_TOKEN;
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, token, ""),
            abi.encode(
                OracleUtils.ValidatedPrice(token, 2e30, 3e30, 2e30, 3e30, block.timestamp, GMX_CHAINLINK_PRICE_FEED)
            )
        );

        Price.Props memory price = gmxHarness.safeGetGmxPrice(token);
        assertEq(price.min, 2e30);
        assertEq(price.max, 3e30);
    }

    /// @notice Unmapped tokens return a zero price without calling the zero address feed.
    function test_SafeGetGmxPrice_UnmappedToken_ReturnsZero() public {
        address token = address(0xABCD);
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, token, ""),
            abi.encode("no price feed")
        );

        Price.Props memory price = gmxHarness.safeGetGmxPrice(token);
        assertEq(price.min, 0);
        assertEq(price.max, 0);
    }

    function test_IsIndexTokenPriced_Provider() public {
        address token = SPY_TOKEN;
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, token, ""),
            abi.encode(
                OracleUtils.ValidatedPrice(token, 1e30, 1e30, 1e30, 1e30, block.timestamp, GMX_CHAINLINK_PRICE_FEED)
            )
        );

        assertTrue(gmxHarness.isIndexTokenPriced(token));
    }

    function test_IsIndexTokenPriced_Fallback() public {
        address token = SPY_TOKEN;
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, token, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            SPY_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0.5e8), uint256(0), block.timestamp, uint80(1))
        );

        assertTrue(gmxHarness.isIndexTokenPriced(token));
    }

    /// @notice A fallback feed that returns a non-positive price is treated as unpriced.
    function test_IsIndexTokenPriced_Fallback_InvalidPrice_ReturnsFalse() public {
        address token = SPY_TOKEN;
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, token, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            SPY_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0), uint256(0), block.timestamp, uint80(1))
        );

        assertFalse(gmxHarness.isIndexTokenPriced(token));
    }

    function test_IsIndexTokenPriced_NotMapped() public {
        address token = address(0xABCD);
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, token, ""),
            abi.encode("no price feed")
        );

        assertFalse(gmxHarness.isIndexTokenPriced(token));
    }

    function test_IsIndexTokenPriced_ZeroAddress() public view {
        assertFalse(gmxHarness.isIndexTokenPriced(address(0)));
    }

    /// @notice A fallback feed past the 26h staleness bound is treated as unpriced,
    ///  so new exposure on that index token is blocked.
    function test_IsIndexTokenPriced_Fallback_StalePastBound_ReturnsFalse() public {
        vm.warp(1_700_000_000);
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SPY_TOKEN, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            SPY_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0.5e8), uint256(0), block.timestamp - 27 hours, uint80(1))
        );

        assertFalse(gmxHarness.isIndexTokenPriced(SPY_TOKEN));
    }

    /// @notice SPY regression: a feed updated just past its 24h heartbeat (+25s jitter)
    ///  but within the 26h bound must NOT block new exposure.
    function test_IsIndexTokenPriced_Fallback_HeartbeatJitter_ReturnsTrue() public {
        vm.warp(1_700_000_000);
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SPY_TOKEN, ""),
            abi.encode("no price feed")
        );
        vm.mockCall(
            SPY_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(0.5e8), uint256(0), block.timestamp - 24 hours - 25 seconds, uint80(1))
        );

        assertTrue(gmxHarness.isIndexTokenPriced(SPY_TOKEN));
    }

    /// @notice Zero long/short token price on an executed position with positive PnL:
    ///  GMX's getPositionPnlUsd silently skips the pool-amount cap when the pnl token
    ///  price is zero, so the reader returns uncapped PnL — no fabrication, no revert.
    ///  GmxLib must value the position with PnL included (guard only checks index and
    ///  collateral prices).
    function test_GetGmxPositionBalances_ZeroLongShortPrice_PnlStillValued() public {
        uint256 collateralAmount = 1000e6;
        int256 basePnlUsd = 100e30; // reader-returned uncapped +$100 PnL

        Position.Props[] memory positions = new Position.Props[](1);
        positions[0].addresses.collateralToken = COL_TOKEN;
        positions[0].addresses.market = MARKET;
        positions[0].numbers.collateralAmount = collateralAmount;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(positions));

        Market.Props memory mktData = _buildMarket();
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(mktData));

        // Index price healthy; long/short token prices zero (cap skipped inside the reader).
        OracleUtils.ValidatedPrice memory price = _defaultPrice();
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, INDEX_TOKEN, ""),
            abi.encode(price)
        );
        OracleUtils.ValidatedPrice memory zeroPrice;
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, LONG_TOKEN, ""),
            abi.encode(zeroPrice)
        );
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, SHORT_TOKEN, ""),
            abi.encode(zeroPrice)
        );

        ReaderPositionUtils.PositionInfo[] memory posInfos = new ReaderPositionUtils.PositionInfo[](1);
        posInfos[0].position = positions[0];
        posInfos[0].basePnlUsd = basePnlUsd;
        posInfos[0].fees.collateralTokenPrice = Price.Props({min: 1e24, max: 1e24});
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(posInfos)
        );

        ReaderUtils.OrderInfo[] memory emptyOrders = new ReaderUtils.OrderInfo[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(emptyOrders));

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        // Fail-soft: PnL is still valued (no collateral-only fallback, no fabricated cap).
        assertEq(balances.length, 2);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(1100e6)); // 1000e6 + 100e30 / 1e24
    }

    /// @notice Pending-order collateral is reported as raw token amounts and must be
    ///  fully counted even when the collateral token has no GMX price at all.
    function test_GetGmxPositionBalances_PendingOrder_UnpricedCollateralToken_StillCounted() public {
        Position.Props[] memory emptyPos = new Position.Props[](0);
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountPositions.selector), abi.encode(emptyPos));

        ReaderUtils.OrderInfo[] memory orders = new ReaderUtils.OrderInfo[](1);
        orders[0].order.numbers.orderType = Order.OrderType.MarketIncrease;
        orders[0].order.addresses.market = MARKET;
        orders[0].order.addresses.initialCollateralToken = COL_TOKEN;
        orders[0].order.numbers.initialCollateralDeltaAmount = 500e6;
        orders[0].order.numbers.executionFee = 0.001 ether;
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getAccountOrders.selector), abi.encode(orders));
        vm.mockCall(GMX_READER, abi.encodeWithSelector(Reader.getMarket.selector), abi.encode(_buildMarket()));

        // The collateral token cannot be priced via the GMX provider; the pending-order
        //  path must not consult it and must not drop or fabricate the amount.
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeWithSelector(ChainlinkPriceFeedProvider.getOraclePrice.selector, COL_TOKEN, ""),
            abi.encode("no price feed")
        );

        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(POOL);
        assertEq(balances.length, 3);
        assertEq(balances[0].token, COL_TOKEN);
        assertEq(balances[0].amount, int256(500e6));
        assertEq(balances[1].token, WRAPPED_NATIVE);
        assertEq(balances[1].amount, int256(0.001 ether));
        assertEq(balances[2].token, address(0));
        assertEq(balances[2].amount, 1);
    }
}
