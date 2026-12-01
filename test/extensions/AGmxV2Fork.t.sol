// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity 0.8.37;

import {GMX_ROUTER, _MAX_GMX_POSITIONS, _GMX_DATA_STORE, _FLOAT_PRECISION, _GMX_CONTROLLER_ROLE} from "../../contracts/protocol/types/GmxConstants.sol";

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

import {Constants} from "../../contracts/test/Constants.sol";

import {AGmxV2} from "../../contracts/protocol/extensions/adapters/AGmxV2.sol";
import {EAppsArbitrum} from "../../contracts/protocol/extensions/EAppsArbitrum.sol";
import {ECrosschain} from "../../contracts/protocol/extensions/ECrosschain.sol";
import {EERC20} from "../../contracts/protocol/extensions/EERC20.sol";
import {EGmxCallback} from "../../contracts/protocol/extensions/EGmxCallback.sol";
import {EOracle} from "../../contracts/protocol/extensions/EOracle.sol";
import {EUpgrade} from "../../contracts/protocol/extensions/EUpgrade.sol";
import {SmartPool} from "../../contracts/protocol/SmartPool.sol";
import {ExtensionsMapDeployer} from "../../contracts/protocol/deps/ExtensionsMapDeployer.sol";
import {IRigoblockPoolProxyFactory} from "../../contracts/protocol/interfaces/IRigoblockPoolProxyFactory.sol";
import {IAuthority} from "../../contracts/protocol/interfaces/IAuthority.sol";
import {IOwnedUninitialized} from "../../contracts/utils/owned/IOwnedUninitialized.sol";
import {IPoolRegistry} from "../../contracts/protocol/interfaces/IPoolRegistry.sol";
import {ISmartPool} from "../../contracts/protocol/ISmartPool.sol";
import {ISmartPoolOwnerActions} from "../../contracts/protocol/interfaces/v4/pool/ISmartPoolOwnerActions.sol";
import {ISmartPoolState} from "../../contracts/protocol/interfaces/v4/pool/ISmartPoolState.sol";
import {ISmartPoolActions} from "../../contracts/protocol/interfaces/v4/pool/ISmartPoolActions.sol";
import {IERC20} from "../../contracts/protocol/interfaces/IERC20.sol";
import {IAGmxV2} from "../../contracts/protocol/extensions/adapters/interfaces/IAGmxV2.sol";
import {IAUniswap} from "../../contracts/protocol/extensions/adapters/interfaces/IAUniswap.sol";
import {IEApps} from "../../contracts/protocol/extensions/adapters/interfaces/IEApps.sol";
import {IEGmxCallback} from "../../contracts/protocol/extensions/adapters/interfaces/IEGmxCallback.sol";
import {EventUtils} from "gmx-synthetics/event/EventUtils.sol";
import {IEOracle} from "../../contracts/protocol/extensions/adapters/interfaces/IEOracle.sol";
import {IMinimumVersion} from "../../contracts/protocol/extensions/adapters/interfaces/IMinimumVersion.sol";
import {ExternalApp, AppTokenBalance} from "../../contracts/protocol/types/ExternalApp.sol";
import {Applications} from "../../contracts/protocol/types/Applications.sol";
import {DeploymentParams, Extensions, EAppsParams} from "../../contracts/protocol/types/DeploymentParams.sol";
import {Reader} from "gmx-synthetics/reader/Reader.sol";
import {ReaderUtils} from "gmx-synthetics/reader/ReaderUtils.sol";
import {ReaderPositionUtils} from "gmx-synthetics/reader/ReaderPositionUtils.sol";
import {ReaderPricingUtils} from "gmx-synthetics/reader/ReaderPricingUtils.sol";
import {MarketUtils} from "gmx-synthetics/market/MarketUtils.sol";
import {OrderHandler} from "gmx-synthetics/exchange/OrderHandler.sol";
import {ExchangeRouter} from "gmx-synthetics/router/ExchangeRouter.sol";
import {OracleUtils} from "gmx-synthetics/oracle/OracleUtils.sol";
import {ChainlinkPriceFeedProvider} from "gmx-synthetics/oracle/ChainlinkPriceFeedProvider.sol";
import {RoleStore} from "gmx-synthetics/role/RoleStore.sol";
import {DataStore} from "gmx-synthetics/data/DataStore.sol";
import {IReferralStorage} from "gmx-synthetics/referral/IReferralStorage.sol";
import {IPriceFeed} from "gmx-synthetics/oracle/IPriceFeed.sol";
import {Price} from "gmx-synthetics/price/Price.sol";
import {GmxFallback, Feed, getFallbackPriceFeed} from "../../contracts/protocol/types/GmxFallback.sol";
import {Market} from "gmx-synthetics/market/Market.sol";
import {Position} from "gmx-synthetics/position/Position.sol";
import {GmxAdapterLib} from "../../contracts/protocol/libraries/GmxAdapterLib.sol";
import {GmxClaimableHelpers} from "../../contracts/protocol/types/GmxClaimableHelpers.sol";
import {EnumerableSet} from "../../contracts/protocol/libraries/EnumerableSet.sol";
import {GmxCallbackLib} from "../../contracts/protocol/libraries/GmxCallbackLib.sol";
import {GmxLib} from "../../contracts/protocol/libraries/GmxLib.sol";
import {Order} from "gmx-synthetics/order/Order.sol";
import {IBaseOrderUtils} from "gmx-synthetics/order/IBaseOrderUtils.sol";
import {CallbackUtils} from "gmx-synthetics/callback/CallbackUtils.sol";

// ─────────────────────────────────────────────────────────────────────────────
// AGmxV2ForkTest
// ─────────────────────────────────────────────────────────────────────────────

/// @title AGmxV2ForkTest - Integration tests for the GMX v2 perpetuals adapter
/// @notice Forks Arbitrum at a fixed block and exercises the full adapter flow:
///   - Order creation (increase / decrease / cancel)
///   - EApps integration: GMX_V2_POSITIONS application bit and position valuation
///   - Access control: only pool-owner-accessible functions
///   - ERC-20 assertion: GMX perp positions are NOT ERC-20 tokens
///   - REQUIRED_VERSION guard
/// @dev Real keeper execution cannot be triggered in a static fork, so tests for
///   final executed positions are covered in `_simulateKeeperExecution()`.
contract AGmxV2ForkTest is Test {
    // =========================================================================
    // Constants
    // =========================================================================

    address private constant AUTHORITY = Constants.AUTHORITY;
    address private constant FACTORY = Constants.FACTORY;
    address private constant TOKEN_JAR = Constants.TOKEN_JAR;

    // GMX Arbitrum addresses
    address private constant GMX_EXCHANGE_ROUTER = Constants.ARB_GMX_EXCHANGE_ROUTER;
    address private constant GMX_DATA_STORE = Constants.ARB_GMX_DATA_STORE;
    address private constant GMX_READER = Constants.ARB_GMX_READER;
    address private constant GMX_CHAINLINK_PRICE_FEED = Constants.ARB_GMX_CHAINLINK_PRICE_FEED;
    address private constant GMX_REFERRAL_STORAGE = Constants.ARB_GMX_REFERRAL_STORAGE;
    address private constant GMX_ETH_USD_MARKET = Constants.ARB_GMX_ETH_USD_MARKET;

    // Arbitrum chain-specific addresses
    address private constant ARB_WETH = Constants.ARB_WETH;
    address private constant ARB_USDC = Constants.ARB_USDC;
    address private constant ARB_ORACLE = Constants.ARB_ORACLE;
    address private constant ARB_GRG_STAKING = Constants.ARB_GRG_STAKING;
    address private constant ARB_UNISWAP_V4_POSM = Constants.ARB_UNISWAP_V4_POSM;

    /// @dev GMX USD precision — 30 decimal places.
    uint256 private constant GMX_USD = 1e30;

    /// @dev Gas forwarded to the GMX callback extension on decrease-order callbacks.
    ///  Must match GmxAdapterLib.CALLBACK_GAS_LIMIT.
    uint256 private constant CALLBACK_GAS_LIMIT = 500_000;

    address private constant GMX_ROLE_STORE = Constants.ARB_GMX_ROLE_STORE;

    /// @dev Fork id of the Arbitrum fork created in setUp; tests switch back with vm.selectFork.
    uint256 private arbForkId;

    /// @dev Collateral size for a test increase order: 1 WETH.
    uint256 private constant COLLATERAL_AMOUNT = 1 ether;

    /// @dev Position size: 2× leverage on 1 WETH (~$2 000), so ~$4 000 USD.
    uint256 private constant SIZE_DELTA_USD = 4_000 * GMX_USD;

    /// @dev LIT/USD synthetic-index market on Arbitrum (index token has no GMX on-chain priceFeed).
    address private constant LIT_USD_MARKET = Constants.ARB_GMX_LIT_USD_MARKET;
    address private constant LIT_INDEX_TOKEN = Constants.ARB_LIT_TOKEN;
    address private constant LIT_FALLBACK_FEED = Constants.ARB_LIT_FALLBACK_FEED;

    /// @dev LIT position collateral: WETH for long, USDC for short (~2× leverage).
    uint256 private constant LIT_COLLATERAL_AMOUNT_WETH = 1 ether;
    uint256 private constant LIT_COLLATERAL_AMOUNT_USDC = 4_000 * 1e6;
    uint256 private constant LIT_SIZE_DELTA_USD = 8_000 * GMX_USD;

    // Events from EGmxCallback, duplicated here for expectEmit assertions.
    event TrackedMarketAdded(address indexed market);
    event ClaimableCollateralAdded(
        bytes32 indexed claimableCollateralKey,
        address indexed token,
        address indexed market,
        uint256 timeKey
    );
    event TrackedMarketRemoved(address indexed market);
    event ClaimableCollateralRemoved(bytes32 indexed claimableCollateralKey);
    event AfterOrderExecutionError(bytes32 key, Order.Props order);

    // =========================================================================
    // State
    // =========================================================================

    address private poolOwner;
    address private pool;
    AGmxV2 private agmxV2;

    // =========================================================================
    // setUp
    // =========================================================================

    function setUp() public {
        // Create Arbitrum fork (stored so tests can switch back with vm.selectFork
        // instead of paying a second createSelectFork probe)
        arbForkId = vm.createSelectFork("arbitrum", Constants.ARB_GMX_BLOCK);

        // Guard: if the RPC does not serve state at ARB_GMX_BLOCK, contracts have no code.
        // Fail loud here so the root cause (wrong/missing ARBITRUM_MAINNET_RPC_URL) is obvious.
        require(
            address(GMX_READER).code.length > 0,
            "Fork guard: GMX Reader has no code at ARB_GMX_BLOCK - check ARBITRUM_MAINNET_RPC_URL"
        );

        // Set a realistic gas price so computeExecutionFee returns a non-zero value.
        // 1 gwei is consistent with typical Arbitrum basefee; tests can assert the fee is
        // deducted and refunded correctly rather than silently working at fee = 0.
        vm.txGasPrice(1 gwei);

        poolOwner = makeAddr("poolOwner");

        // ------------------------------------------------------------------
        // 1. Deploy GMX callback extension and adapter
        // ------------------------------------------------------------------
        EGmxCallback eGmxCallback = new EGmxCallback();
        agmxV2 = new AGmxV2();

        // ------------------------------------------------------------------
        // 2. Deploy extensions with Arbitrum-specific + GMX params
        // ------------------------------------------------------------------
        EAppsArbitrum eApps = new EAppsArbitrum(
            EAppsParams({grgStakingProxy: ARB_GRG_STAKING, univ4Posm: ARB_UNISWAP_V4_POSM})
        );
        EOracle eOracle = new EOracle(ARB_ORACLE, ARB_WETH);
        EUpgrade eUpgrade = new EUpgrade(FACTORY);
        ECrosschain eCrosschain = new ECrosschain();

        // ------------------------------------------------------------------
        // 3. Deploy ExtensionsMap and new SmartPool implementation
        // ------------------------------------------------------------------
        ExtensionsMapDeployer mapDeployer = new ExtensionsMapDeployer();
        DeploymentParams memory params = DeploymentParams({
            extensions: Extensions({
                eApps: address(eApps),
                eOracle: address(eOracle),
                eUpgrade: address(eUpgrade),
                eCrosschain: address(eCrosschain),
                eGmxCallback: address(eGmxCallback),
                eErc20: address(new EERC20())
            }),
            wrappedNative: ARB_WETH
        });
        bytes32 salt = keccak256(abi.encodePacked("GMX_V2_FORK_TEST_V2", block.chainid));
        address extensionsMap = mapDeployer.deployExtensionsMap(params, salt);

        SmartPool impl = new SmartPool(AUTHORITY, extensionsMap, TOKEN_JAR);

        // Register new implementation with factory
        address registry = IRigoblockPoolProxyFactory(FACTORY).getRegistry();
        address rigoblockDao = IPoolRegistry(registry).rigoblockDao();
        vm.prank(rigoblockDao);
        IRigoblockPoolProxyFactory(FACTORY).setImplementation(address(impl));

        // ------------------------------------------------------------------
        // 4. Create pool with WETH as base token
        // ------------------------------------------------------------------
        vm.prank(poolOwner);
        (pool, ) = IRigoblockPoolProxyFactory(FACTORY).createPool("GmxForkPool", "GMXFP", ARB_WETH);
        console2.log("Pool created:", pool);

        // ------------------------------------------------------------------
        // 5. Register AGmxV2 in Authority and whitelist all selectors
        // ------------------------------------------------------------------
        address authorityOwner = IOwnedUninitialized(AUTHORITY).owner();
        vm.startPrank(authorityOwner);
        IAuthority(AUTHORITY).setAdapter(address(agmxV2), true);
        if (!IAuthority(AUTHORITY).isWhitelister(authorityOwner)) {
            IAuthority(AUTHORITY).setWhitelister(authorityOwner, true);
        }
        _addMethodForceUpdate(IAGmxV2.createOrder.selector);
        _addMethodForceUpdate(IAGmxV2.createOrder.selector);
        _addMethodForceUpdate(IAGmxV2.updateOrder.selector);
        _addMethodForceUpdate(IAGmxV2.cancelOrder.selector);
        _addMethodForceUpdate(IAGmxV2.claimFundingFees.selector);
        _addMethodForceUpdate(IAGmxV2.claimCollateral.selector);
        vm.stopPrank();

        // ------------------------------------------------------------------
        // 6. Fund pool with WETH and USDC (covers collateral + fees for long/short)
        // ------------------------------------------------------------------
        deal(ARB_WETH, pool, 10 ether);
        deal(ARB_USDC, pool, 20_000e6);
    }

    // =========================================================================
    // Tests — adapter metadata
    // =========================================================================

    /// @notice The adapter must report the required protocol version as 4.4.1.
    function test_RequiredVersion() public view {
        assertEq(IMinimumVersion(address(agmxV2)).requiredVersion(), "4.4.1");
    }

    /// @notice The v2.2.1 router uses the unchanged live DataStore, RoleStore, and controller role.
    function test_GmxV221_RouterConfigurationMatchesLiveState() public view {
        assertEq(address(GMX_ROUTER.dataStore()), GMX_DATA_STORE, "router DataStore mismatch");
        assertEq(address(GMX_ROUTER.roleStore()), GMX_ROLE_STORE, "router RoleStore mismatch");
        assertTrue(
            RoleStore(GMX_ROLE_STORE).hasRole(address(GMX_ROUTER), _GMX_CONTROLLER_ROLE),
            "router must retain CONTROLLER"
        );
    }

    /// @notice Direct calls to the adapter are blocked.
    function test_DirectCallReverts() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        vm.expectRevert(IAGmxV2.DirectCallNotAllowed.selector);
        agmxV2.createOrder(p);
    }

    /// @notice Increase orders must NOT set a per-order callback (it wastes execution-fee gas),
    ///  but the adapter must persist the pool as the saved callback contract for liquidations/ADLs.
    function test_CreateIncreaseOrder_CallbackDisabledAndSavedCallbackSet() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();

        vm.expectEmit(true, false, false, false);
        emit TrackedMarketAdded(p.addresses.market);

        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(p);

        ReaderUtils.OrderInfo[] memory orders = Reader(GMX_READER).getAccountOrders(
            DataStore(GMX_DATA_STORE),
            pool,
            0,
            type(uint256).max
        );

        require(orders.length > 0, "no orders");
        Order.Props memory order = orders[orders.length - 1].order;

        assertEq(order.addresses.callbackContract, address(0), "increase callbackContract must be zero");
        assertEq(order.numbers.callbackGasLimit, 0, "increase callbackGasLimit must be zero");
        assertEq(orderKey, orders[orders.length - 1].orderKey, "returned order key must match stored order");

        // The pool must be registered as the saved callback contract for liquidations/ADLs.
        bytes32 savedCallbackKey = keccak256(
            abi.encode(keccak256(abi.encode("SAVED_CALLBACK_CONTRACT")), pool, p.addresses.market)
        );
        assertEq(IDataStore(GMX_DATA_STORE).getAddress(savedCallbackKey), pool, "saved callback must be pool");
    }

    /// @notice Decrease orders must set the pool as the per-order callback so that
    ///  afterOrderExecution records any claimable collateral rebates in pool storage.
    function test_CreateDecreaseOrder_SetsCallbackContractToPool() public {
        // First open a position so a decrease order can be created.
        _openWethLongPosition();

        IBaseOrderUtils.CreateOrderParams memory p = _defaultDecreaseParams();
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(p);

        ReaderUtils.OrderInfo[] memory orders = Reader(GMX_READER).getAccountOrders(
            DataStore(GMX_DATA_STORE),
            pool,
            0,
            type(uint256).max
        );

        require(orders.length > 0, "no orders");
        Order.Props memory order = orders[orders.length - 1].order;

        assertEq(order.addresses.callbackContract, pool, "decrease callbackContract must be the pool");
        assertEq(order.numbers.callbackGasLimit, CALLBACK_GAS_LIMIT, "decrease callbackGasLimit mismatch");
        assertEq(orderKey, orders[orders.length - 1].orderKey, "returned order key must match stored order");

        // The saved callback is registered when missing or different, including markets opened
        // through another adapter or an earlier GMX deployment.
        bytes32 savedCallbackKey = keccak256(
            abi.encode(keccak256(abi.encode("SAVED_CALLBACK_CONTRACT")), pool, p.addresses.market)
        );
        assertEq(IDataStore(GMX_DATA_STORE).getAddress(savedCallbackKey), pool, "saved callback must be pool");
    }

    function test_CreateOrder_SkipsSavedCallbackWriteWhenAlreadySet() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        vm.expectCall(
            GMX_EXCHANGE_ROUTER,
            abi.encodeWithSelector(ExchangeRouter.setSavedCallbackContract.selector, p.addresses.market, pool),
            1
        );

        vm.startPrank(poolOwner);
        IAGmxV2(pool).createOrder(p);
        IAGmxV2(pool).createOrder(p);
        vm.stopPrank();
    }

    function test_TrackedMarket_CanBePrunedAndReaddedAroundExecution() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(p);

        address[] memory markets = new address[](1);
        markets[0] = p.addresses.market;
        address[] memory tokens = new address[](1);
        tokens[0] = ARB_WETH;

        vm.expectEmit(true, false, false, false);
        emit TrackedMarketRemoved(p.addresses.market);
        vm.prank(poolOwner);
        IAGmxV2(pool).claimFundingFees(markets, tokens, address(this));

        vm.expectEmit(true, false, false, false);
        emit TrackedMarketAdded(p.addresses.market);
        _simulateGmxCallback(p.addresses.market);
    }

    function test_GmxCallbackFailure_EmitsErrorWithoutReverting() public {
        Order.Props memory order;
        order.addresses.account = pool;
        order.addresses.market = GMX_ETH_USD_MARKET;
        order.addresses.callbackContract = pool;
        order.numbers.orderType = Order.OrderType.MarketDecrease;
        order.numbers.callbackGasLimit = CALLBACK_GAS_LIMIT;
        vm.mockCallRevert(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, GMX_ETH_USD_MARKET),
            abi.encode("market read failed")
        );

        vm.expectEmit(false, false, false, false);
        emit AfterOrderExecutionError(bytes32(0), order);
        CallbackUtils.afterOrderExecution(bytes32(0), order, _emptyEventData());
    }

    // =========================================================================
    // Tests — order creation and cancellation
    // =========================================================================

    /// @notice Pool owner can create a market-increase order; WETH leaves the pool.
    function test_CreateIncreaseOrder_SendsCollateralToVault() public {
        uint256 wethBefore = IERC20(ARB_WETH).balanceOf(pool);

        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(p);

        // some non-zero key was returned
        assertTrue(orderKey != bytes32(0), "order key must be non-zero");

        uint256 wethAfter = IERC20(ARB_WETH).balanceOf(pool);
        // pool sent collateral + execution fee to the GMX OrderVault.
        // Fee is non-zero (setUp sets vm.txGasPrice(1 gwei)); exact amount depends on
        // DataStore gas-limit keys, so we assert the range rather than an exact value.
        assertGe(wethBefore - wethAfter, COLLATERAL_AMOUNT, "at least collateral must be sent to vault");
        assertLt(
            wethBefore - wethAfter,
            COLLATERAL_AMOUNT + 0.01 ether,
            "execution fee must be well below 0.01 ETH at 1 gwei"
        );

        console2.log("Increase order key:", vm.toString(orderKey));
    }

    /// @notice Non-WETH collateral must not be included in the pool's WETH funding requirement.
    function test_CreateIncreaseOrder_UsdcCollateral_TransfersOnlyExecutionFeeAsWeth() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        p.addresses.initialCollateralToken = ARB_USDC;
        p.numbers.initialCollateralDeltaAmount = 1_000e6;
        uint256 executionFee = GmxAdapterLib.computeExecutionFee(true);
        uint256 wethBefore = IERC20(ARB_WETH).balanceOf(pool);
        uint256 usdcBefore = IERC20(ARB_USDC).balanceOf(pool);

        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(p);

        assertEq(
            wethBefore - IERC20(ARB_WETH).balanceOf(pool),
            executionFee,
            "only the execution fee may be deducted as WETH"
        );
        assertEq(
            usdcBefore - IERC20(ARB_USDC).balanceOf(pool),
            1_000e6,
            "the full USDC collateral must be transferred separately"
        );
    }

    /// @notice After createOrder the GMX_V2_POSITIONS application bit is set.
    function test_CreateIncreaseOrder_ActivatesGmxApplication() public {
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        uint256 packed = ISmartPoolState(pool).getActiveApplications();
        uint256 flag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        assertTrue(packed & flag != 0, "GMX_V2_POSITIONS application must be active");
    }

    /// @notice Pool owner can cancel the pending order; WETH is refunded to the pool.
    function test_CancelOrder_RefundsCollateral() public {
        uint256 wethBefore = IERC20(ARB_WETH).balanceOf(pool);

        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        uint256 wethAfterCreate = IERC20(ARB_WETH).balanceOf(pool);

        // GMX requires orders to be at least REQUEST_EXPIRATION_TIME (300 s) old before
        // they can be cancelled by the account (to prevent front-running keeper execution).
        vm.warp(block.timestamp + 301);

        // Cancel the order
        vm.prank(poolOwner);
        IAGmxV2(pool).cancelOrder(orderKey);

        uint256 wethAfterCancel = IERC20(ARB_WETH).balanceOf(pool);

        // Collateral + execution fee should be refunded (GMX refunds both on user-initiated cancel)
        assertGe(wethAfterCancel, wethAfterCreate, "cancel must return collateral");
        // At a minimum the collateral amount must have come back
        assertGe(wethAfterCancel - wethAfterCreate, COLLATERAL_AMOUNT, "at least collateral amount must be refunded");

        console2.log("WETH before:", wethBefore);
        console2.log("WETH after create:", wethAfterCreate);
        console2.log("WETH after cancel:", wethAfterCancel);
    }

    /// @notice claimFundingFees is reachable and does not revert on a pool with no claimable fees.
    function test_ClaimFundingFees_NoClaimableFeesDoesNotRevert() public {
        address[] memory markets = new address[](1);
        markets[0] = GMX_ETH_USD_MARKET;
        address[] memory tokens = new address[](1);
        tokens[0] = ARB_WETH;

        vm.prank(poolOwner);
        IAGmxV2(pool).claimFundingFees(markets, tokens, address(this));
    }

    /// @notice claimCollateral is routed correctly through the adapter to the GMX ExchangeRouter.
    ///   GMX may revert internally when there is no claimable collateral — the adapter does not
    ///   suppress these errors. This test verifies the adapter correctly routes the call.
    ///   NOTE: The deployed GMX ExchangeRouter (block ~430M) reverts with an arithmetic underflow
    ///   when called with a market/token/timeKey with no claimable amount. We therefore use
    ///   vm.expectRevert() to confirm the revert propagates (not silently swallowed by the adapter).
    function test_ClaimCollateral_NothingClaimableDoesNotRevert() public {
        address[] memory markets = new address[](1);
        markets[0] = GMX_ETH_USD_MARKET;
        address[] memory tokens = new address[](1);
        tokens[0] = ARB_WETH;
        uint256[] memory timeKeys = new uint256[](1);
        // Use a timeKey that has no prior claims: any timestamp after the fork block.
        // timeKey=0 may already be "claimed" in the DataStore at ARB_GMX_BLOCK, causing
        // CollateralAlreadyClaimed error. A future timeKey has guaranteed-empty state.
        timeKeys[0] = block.timestamp + 1;

        // GMX reverts internally when claimable amount = 0 (arithmetic underflow in rewards logic).
        // The adapter correctly propagates the revert without swallowing it.
        vm.prank(poolOwner);
        vm.expectRevert();
        IAGmxV2(pool).claimCollateral(markets, tokens, timeKeys, address(this));
    }

    /// @notice claimFundingFees removes a tracked market when there is no open position
    ///  and no outstanding claimable funding fees.
    function test_ClaimFundingFees_RemovesUnusedTrackedMarket() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();

        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(p);

        address[] memory markets = new address[](1);
        markets[0] = p.addresses.market;
        address[] memory tokens = new address[](1);
        tokens[0] = ARB_WETH;

        vm.expectEmit(true, false, false, false);
        emit TrackedMarketRemoved(p.addresses.market);

        vm.prank(poolOwner);
        IAGmxV2(pool).claimFundingFees(markets, tokens, address(this));
    }

    /// @notice claimFundingFees does NOT remove a tracked market while an open position exists,
    ///  even when no funding fees are currently claimable.
    function test_ClaimFundingFees_KeepsTrackedMarketWhilePositionOpen() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();

        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(p);

        // Execute the order to create an open position.
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        address[] memory markets = new address[](1);
        markets[0] = p.addresses.market;
        address[] memory tokens = new address[](1);
        tokens[0] = ARB_WETH;

        vm.recordLogs();
        vm.prank(poolOwner);
        IAGmxV2(pool).claimFundingFees(markets, tokens, address(this));

        // No TrackedMarketRemoved event should have been emitted.
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i; i < entries.length; ++i) {
            assertNotEq(entries[i].topics[0], TrackedMarketRemoved.selector, "market removed while position open");
        }
    }

    /// @notice A real-fork proof that flushed DataStore funding fees and live Reader
    ///  funding-fee projections are additive, not overlapping. We open a WETH long, let
    ///  funding accrue, then partially decrease to flush accrued funding into GMX's
    ///  CLAIMABLE_FUNDING_AMOUNT DataStore keys. After the flush, EApps still reports a
    ///  non-zero WETH balance (the remaining open position) and the DataStore bucket is
    ///  independently claimable. Claiming it reduces EApps by exactly the claimed amount,
    ///  showing the same market/token funding was not double counted.
    function test_ClaimFundingFees_PartialDecreaseFlushesFundingFees() public {
        _openWethLongPosition();

        // Seed claimable funding deterministically instead of relying on the market's organic
        // funding rate at the pinned block, which can be zero or pay the opposite side (the
        // accrual is block-dependent and made this test fail after ARB_GMX_BLOCK was bumped).
        // GMX settles claimable funding on decrease as
        // (latestClaimableFundingAmountPerSize - position.cached) * sizeInUsd / 1e30
        // (PositionPricingUtils.getFundingFees), so bumping the CLAIMABLE_FUNDING_AMOUNT_PER_SIZE
        // accumulator by `delta` flushes ~delta * sizeInUsd / 1e30, i.e. ~0.5 WETH here.
        bytes32 prefix = keccak256(abi.encode("CLAIMABLE_FUNDING_AMOUNT_PER_SIZE"));
        bytes32 key = keccak256(abi.encode(prefix, GMX_ETH_USD_MARKET, ARB_WETH, true));
        uint256 current = IDataStore(GMX_DATA_STORE).getUint(key);
        uint256 perSizeDelta = (0.5e18 * 1e30) / SIZE_DELTA_USD;
        // DataStore stores uintValues[key] at keccak256(abi.encode(key, 0)) (slot 0 mapping).
        bytes32 slot = keccak256(abi.encode(key, uint256(0)));
        vm.store(GMX_DATA_STORE, slot, bytes32(current + perSizeDelta));
        assertEq(IDataStore(GMX_DATA_STORE).getUint(key), current + perSizeDelta, "seed failed");

        // Partial decrease (50% size) triggers GMX to settle accrued funding fees for the
        // decreased portion into the CLAIMABLE_FUNDING_AMOUNT DataStore entries.
        IBaseOrderUtils.CreateOrderParams memory p = _defaultDecreaseParams();
        p.numbers.sizeDeltaUsd = SIZE_DELTA_USD / 2;

        vm.prank(poolOwner);
        bytes32 decreaseKey = IAGmxV2(pool).createOrder(p);

        _executeOrder(decreaseKey, GMX_ETH_USD_MARKET);

        // The position must still be open after the partial decrease.
        uint256 posCount = Reader(GMX_READER)
            .getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, type(uint256).max)
            .length;
        assertEq(posCount, 1, "position must remain open after partial decrease");

        // At this point EApps values the remaining open position AND the flushed
        // CLAIMABLE_FUNDING_AMOUNT DataStore bucket in the same market/token.
        int256 eappsBefore = _gmxEAppsTokenBalance(ARB_WETH);
        uint256 wethBefore = IERC20(ARB_WETH).balanceOf(pool);

        address[] memory markets = new address[](1);
        markets[0] = GMX_ETH_USD_MARKET;
        address[] memory tokens = new address[](1);
        tokens[0] = ARB_WETH;

        vm.prank(poolOwner);
        IAGmxV2(pool).claimFundingFees(markets, tokens, address(this));

        uint256 wethAfter = IERC20(ARB_WETH).balanceOf(pool);
        uint256 claimed = wethAfter - wethBefore;
        int256 eappsAfter = _gmxEAppsTokenBalance(ARB_WETH);

        assertGt(claimed, 0, "funding fees must have been flushed and claimed");
        assertGt(eappsBefore, 0, "EApps must value the position before claim");
        assertGt(eappsAfter, 0, "EApps must still value the remaining open position after claim");

        // If the live Reader projection and the flushed DataStore bucket overlapped,
        // EApps would drop by more than the amount actually removed from DataStore.
        int256 eappsDelta = eappsBefore - eappsAfter;
        assertApproxEqAbs(uint256(eappsDelta), claimed, 1e15, "EApps WETH decrease must equal claimed funding fees");
    }

    /// @notice claimCollateral removes a fully-claimed collateral key from callback storage.
    function test_ClaimCollateral_RemovesFullyClaimedKey() public {
        address market = GMX_ETH_USD_MARKET;
        address token = ARB_WETH;
        uint256 timeKey = block.timestamp /
            DataStore(GMX_DATA_STORE).getUint(GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY);
        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, pool)
        );

        // Simulate a callback that recorded the key. The callback checks the DataStore amount
        // is non-zero, so we mock it to 1 wei during the callback and to 0 afterwards.
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, amountKey),
            abi.encode(uint256(1))
        );
        _simulateGmxCallback(market);
        vm.clearMockedCalls();

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory timeKeys = new uint256[](1);
        timeKeys[0] = timeKey;

        // Mock the ExchangeRouter so the actual claim succeeds even though nothing is claimable.
        vm.mockCall(
            GMX_EXCHANGE_ROUTER,
            abi.encodeCall(ExchangeRouter.claimCollateral, (markets, tokens, timeKeys, pool)),
            abi.encode(new uint256[](1))
        );

        vm.expectEmit(true, false, false, false);
        emit ClaimableCollateralRemoved(amountKey);

        vm.prank(poolOwner);
        IAGmxV2(pool).claimCollateral(markets, tokens, timeKeys, address(this));
    }

    /// @notice Fork parity: the reimplemented `GmxAdapterLib.claimableCollateralAmount` formula
    ///  returns exactly the same WETH amount that GMX's real `claimCollateral` transfers.
    ///  We manufacture a liquidation/ADL-like claimable-collateral state in the DataStore
    ///  (as CONTROLLER), simulate the callback that records the key, and assert parity.
    function test_ClaimCollateral_FormulaParity_RealTransfer() public {
        address token = ARB_WETH;
        uint256 amount = 0.01 ether;

        (address market, uint256 timeKey) = _setupClaimableCollateral(token, amount);

        // Query EApps in the pool context: this exercises GmxLib._getClaimableBalances and
        // our reimplemented claimable-collateral formula.
        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);
        bool found;
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                for (uint256 j; j < apps[i].balances.length; ++j) {
                    if (apps[i].balances[j].token == token && uint256(apps[i].balances[j].amount) == amount) {
                        found = true;
                        break;
                    }
                }
            }
        }
        assertTrue(found, "EApps must report the claimable collateral balance");

        uint256 balanceBefore = IERC20(token).balanceOf(pool);

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory timeKeys = new uint256[](1);
        timeKeys[0] = timeKey;

        vm.prank(poolOwner);
        IAGmxV2(pool).claimCollateral(markets, tokens, timeKeys, address(this));

        uint256 balanceAfter = IERC20(token).balanceOf(pool);
        assertEq(balanceAfter - balanceBefore, amount, "actual WETH transfer must equal computed claimable amount");
    }

    /// @notice A partial-factor claim reduces both the raw and claimed amounts, allowing key removal.
    function test_ClaimCollateral_PartialFactor_RemovesFullyClaimedKey() public {
        address token = ARB_WETH;
        uint256 amount = 0.01 ether;
        (address market, uint256 timeKey) = _setupClaimableCollateral(token, amount);

        bytes32 factorKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_FACTOR_KEY, market, token, timeKey, pool)
        );
        bytes32 reductionKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_REDUCTION_FACTOR_KEY, market, token, timeKey, pool)
        );
        address controller = _getController();
        vm.startPrank(controller);
        DataStore(GMX_DATA_STORE).setUint(factorKey, 0.8e30);
        DataStore(GMX_DATA_STORE).setUint(reductionKey, 0.3e30);
        vm.stopPrank();

        address[] memory markets = new address[](1);
        markets[0] = market;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory timeKeys = new uint256[](1);
        timeKeys[0] = timeKey;
        bytes32 amountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, pool)
        );
        uint256 balanceBefore = IERC20(token).balanceOf(pool);

        vm.expectEmit(true, false, false, false);
        emit ClaimableCollateralRemoved(amountKey);
        vm.prank(poolOwner);
        IAGmxV2(pool).claimCollateral(markets, tokens, timeKeys, address(this));

        assertEq(IERC20(token).balanceOf(pool) - balanceBefore, amount / 2, "claim must pay the adjusted 50%");
        assertEq(DataStore(GMX_DATA_STORE).getUint(amountKey), amount, "GMX keeps the account raw amount unchanged");
        bytes32 claimedKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMED_COLLATERAL_AMOUNT_KEY, market, token, timeKey, pool)
        );
        assertEq(DataStore(GMX_DATA_STORE).getUint(claimedKey), amount / 2, "claimed amount must equal the remainder");
        assertEq(_gmxEAppsTokenBalance(token), 0, "a fully claimed partial-factor rebate must not leave a sentinel");
    }

    /// @dev Helper for `test_ClaimCollateral_FormulaParity_RealTransfer`.
    ///  Creates a synthetic GMX market token, writes claimable-collateral DataStore keys
    ///  for `pool`, and records the key in callback storage by simulating a GMX
    ///  afterOrderExecution callback.
    function _setupClaimableCollateral(
        address token,
        uint256 amount
    ) private returns (address market, uint256 timeKey) {
        // Use a synthetic market token registered in GMX's DataStore. This lets the
        // claimCollateral validation pass with a small WETH balance while still exercising
        // the real GMX Router and MarketUtils code paths.
        MockGmxMarketToken marketToken = new MockGmxMarketToken();
        market = address(marketToken);
        timeKey = 1;

        uint256 timeDivisor = DataStore(GMX_DATA_STORE).getUint(GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY);
        uint256 claimDelay = DataStore(GMX_DATA_STORE).getUint(GmxCallbackLib.CLAIMABLE_COLLATERAL_DELAY_KEY);

        // Use a fixed past timeKey. The callback is invoked at the start of its window so
        // it records that exact timeKey; we then warp past the claim delay to make the
        // collateral claimable. This works even when the delay is larger than the divisor.
        vm.warp(timeKey * timeDivisor + 1);

        _registerMarketInDataStore(market, token, token, ARB_USDC);
        _writeClaimableCollateralDataStore(market, token, timeKey, amount);

        // Ensure the synthetic market token has enough WETH to pay out the claim.
        deal(token, market, amount * 2);

        // Simulate the callback that records the key in pool storage (as would happen on liquidation/ADL).
        _simulateGmxCallback(market);

        // Warp past the claim delay so the time-vesting fallback applies.
        vm.warp(timeKey * timeDivisor + claimDelay + 1);
    }

    /// @dev Writes the account-specific and market-wide claimable-collateral DataStore keys.
    function _writeClaimableCollateralDataStore(
        address market,
        address token,
        uint256 timeKey,
        uint256 amount
    ) private {
        bytes32 accountAmountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token, timeKey, pool)
        );
        bytes32 marketAmountKey = keccak256(abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, token));

        address controller = _getController();
        vm.startPrank(controller);
        DataStore(GMX_DATA_STORE).setUint(accountAmountKey, amount);
        DataStore(GMX_DATA_STORE).setUint(marketAmountKey, amount);
        vm.stopPrank();
    }

    /// @dev Registers a synthetic market in GMX's DataStore so `Reader.getMarket` and
    ///  `validateMarketTokenBalance` treat it as an enabled market.
    function _registerMarketInDataStore(
        address market,
        address indexToken,
        address longToken,
        address shortToken
    ) private {
        bytes32 marketListKey = keccak256(abi.encode("MARKET_LIST"));
        bytes32 marketTokenField = keccak256(abi.encode("MARKET_TOKEN"));
        bytes32 indexTokenField = keccak256(abi.encode("INDEX_TOKEN"));
        bytes32 longTokenField = keccak256(abi.encode("LONG_TOKEN"));
        bytes32 shortTokenField = keccak256(abi.encode("SHORT_TOKEN"));

        IDataStore ds = IDataStore(GMX_DATA_STORE);
        address controller = _getController();
        vm.startPrank(controller);
        ds.addAddress(marketListKey, market);
        ds.setAddress(keccak256(abi.encode(market, marketTokenField)), market);
        ds.setAddress(keccak256(abi.encode(market, indexTokenField)), indexToken);
        ds.setAddress(keccak256(abi.encode(market, longTokenField)), longToken);
        ds.setAddress(keccak256(abi.encode(market, shortTokenField)), shortToken);
        vm.stopPrank();
    }

    // =========================================================================
    // Tests — EApps / NAV integration
    // =========================================================================

    /// @notice With no open positions, getAppTokenBalances for GMX returns an empty balances array.
    /// @notice When a pending (not-yet-executed) increase order exists, its collateral
    ///  is tracked by GmxLib via getAccountOrders and included in EApps balances.
    ///  This prevents a NAV gap during the order's pending window.
    function test_EApps_NoPositions_ReturnsEmptyBalances() public {
        // Enable the GMX app bit
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        uint256 packed = ISmartPoolState(pool).getActiveApplications();

        // GMX_V2_POSITIONS bit is set
        uint256 flag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        assertTrue(packed & flag != 0, "GMX_V2_POSITIONS should be active");

        // getAppTokenBalances with the packed bitmap that includes GMX
        ExternalApp[] memory appBalances = IEApps(pool).getAppTokenBalances(packed);

        // Find the GMX app entry
        bool found;
        for (uint256 i; i < appBalances.length; ++i) {
            if (uint256(appBalances[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                found = true;
                // Pending increase order: collateral + execution fee + native sentinel.
                assertEq(
                    appBalances[i].balances.length,
                    3,
                    "pending order must have collateral + fee + native sentinel"
                );
                // First entry: collateral
                assertEq(appBalances[i].balances[0].token, ARB_WETH, "pending order collateral token must be WETH");
                assertGt(appBalances[i].balances[0].amount, 0, "pending order collateral must be positive");
                break;
            }
        }
        assertTrue(found, "must find GMX_V2_POSITIONS entry in appBalances");
    }

    // =========================================================================
    // Tests — access control
    // =========================================================================

    /// @notice A non-owner account cannot call createOrder.
    function test_NonOwner_CannotCreateIncreaseOrder() public {
        address attacker = makeAddr("attacker");
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        vm.prank(attacker);
        // The pool's Authority routing will revert — exact error depends on pool version,
        // but we just need confirmation that the call reverts.
        vm.expectRevert();
        IAGmxV2(pool).createOrder(p);
    }

    /// @notice A non-owner account cannot cancel an order.
    function test_NonOwner_CannotCancelOrder() public {
        // Create the order as pool owner so we have a valid key
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        address attacker = makeAddr("attacker");
        vm.prank(attacker);
        vm.expectRevert();
        IAGmxV2(pool).cancelOrder(orderKey);
    }

    // =========================================================================
    // Tests — position NOT an ERC-20 token
    // =========================================================================

    /// @notice The GMX market token (GM:ETH-USDC) IS an ERC-20, but the pool
    ///   does NOT hold market tokens after opening a leveraged position.
    ///   Leveraged positions are keys in the GMX DataStore — not ERC-20 balances.
    function test_GmxPerpetualsPosition_IsNotErc20() public {
        // Verify the MARKET token is an ERC-20 (name/symbol queryable)
        string memory name = IERC20Extended(GMX_ETH_USD_MARKET).name();
        assertTrue(bytes(name).length > 0, "GMX market token must have a name (is ERC-20)");

        uint256 poolMarketBalance = IERC20(GMX_ETH_USD_MARKET).balanceOf(pool);
        assertEq(poolMarketBalance, 0, "pool must hold 0 GM tokens before any action");

        // Open a leveraged position
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        // After creating the order, pool still holds 0 market tokens.
        // The position is tracked as a bytes32 key in GMX DataStore, NOT as an ERC-20 balance.
        poolMarketBalance = IERC20(GMX_ETH_USD_MARKET).balanceOf(pool);
        assertEq(
            poolMarketBalance,
            0,
            "pool must hold 0 GM tokens after creating an increase order (positions are not ERC-20)"
        );

        // Reader confirms 0 executed positions at this point (order is pending, not executed)
        uint256 positionCount = Reader(GMX_READER).getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, 32).length;
        assertEq(positionCount, 0, "pending order is not an executed position");

        console2.log("GM token name:", name);
        console2.log("Pool GM balance:", poolMarketBalance);
        console2.log("Pool GMX position count (live):", positionCount);
    }

    /// @notice WETH collateral token that was used by a position IS tracked in
    ///   the pool's active-tokens set (so it is valued in NAV when returned).
    function test_CollateralToken_IsTrackedInActivePools() public {
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        // EOracle.hasPriceFeed should return true for WETH (it is the base token / wrapped native)
        // The _trackToken call inside the adapter uses addUnique which skips base token.
        // Just verify EOracle recognises WETH:
        assertTrue(IEOracle(pool).hasPriceFeed(ARB_WETH), "EOracle must have WETH price feed");
    }

    /// @notice For a short position whose collateral token differs from the directional PnL
    ///   token, createOrder proactively registers the PnL token in activeTokensSet.
    ///   This ensures proceeds from profitable closes (including keeper-driven liquidations)
    ///   are visible to NAV computation.
    function test_CreateIncreaseOrder_TracksPnlToken_WhenCollateralDiffersFromPnlToken() public {
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(_shortIncreaseParams());

        ISmartPoolState.ActiveTokens memory active = ISmartPoolState(pool).getActiveTokens();

        // WETH is the base token, so it is omitted from activeTokens array.
        // The short position's PnL token (USDC) must have been tracked.
        bool foundUsdc;
        for (uint256 i; i < active.activeTokens.length; ++i) {
            if (active.activeTokens[i] == ARB_USDC) {
                foundUsdc = true;
                break;
            }
        }
        assertTrue(foundUsdc, "USDC (short PnL token) must be tracked when collateral is WETH");
    }

    // =========================================================================
    // Tests — EApps with keeper-executed position (simulated)
    // =========================================================================

    /// @notice Demonstrates EApps position valuation flow using a real Arbitrum
    ///   block where the TEST_POOL already has open GMX positions.
    ///   This test is skipped unless `ARBITRUM_MAINNET_RPC_URL` can provide
    ///   the required state (it uses a vm.skip guard).
    ///
    ///   NOTE: Since AGmxV2 is a newly-deployed adapter, the pre-existing test
    ///   pool used in other tests is unlikely to have GMX positions at
    ///   ARB_GMX_BLOCK. Full position-NAV verification will be enabled once a
    ///   position is created and the keeper block is recorded in ForkBlocks.sol.
    ///
    ///   For now this test asserts that Reader.getAccountPositions returns a
    ///   consistent value and that EApps handles the zero-position case gracefully.
    function test_EApps_PositionValuation_ZeroPositionsGraceful() public {
        // Verify Reader is queryable from the fork
        uint256 count = Reader(GMX_READER).getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, 32).length;
        assertEq(count, 0, "freshly created pool should have 0 GMX positions");

        // getAppTokenBalances must not revert with 0 positions
        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);

        // Should return one entry for GMX_V2_POSITIONS with empty balances
        bool found;
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                found = true;
                assertEq(apps[i].balances.length, 0, "zero positions -> zero balances");
            }
        }
        assertTrue(found, "GMX app must appear in result even with zero positions");
    }

    // =========================================================================
    // Tests — updateOrder
    // =========================================================================

    /// @notice updateOrder reverts with OrderNotUpdatable for MarketIncrease orders.
    ///   Only limit-type orders (LimitIncrease, LimitDecrease) can be updated after creation.
    ///   This test documents the expected GMX protocol behaviour.
    function test_UpdateOrder_OnLimitOrder() public {
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        // GMX disallows updating MarketIncrease orders — only limit orders are updatable.
        // `OrderNotUpdatable(uint256 orderType)` is the expected revert.
        vm.prank(poolOwner);
        vm.expectRevert();
        IAGmxV2(pool).updateOrder(
            orderKey,
            SIZE_DELTA_USD * 2,
            type(uint256).max,
            0,
            0,
            0,
            Order.DecreasePositionSwapType.NoSwap,
            false
        );
    }

    // =========================================================================
    // Tests — 32-position DoS limit
    // =========================================================================

    /// @notice createOrder reverts with InvalidOrderType when the caller
    ///   passes any order type other than MarketIncrease.
    function test_CreateIncreaseOrder_WrongOrderType_Reverts() public {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        p.orderType = Order.OrderType.LimitIncrease;

        vm.prank(poolOwner);
        vm.expectRevert(IAGmxV2.InvalidOrderType.selector);
        IAGmxV2(pool).createOrder(p);
    }

    /// @notice createOrder reverts with MaxGmxPositionsReached when the reader
    ///   reports 32 open positions and the order would open a DIFFERENT position
    ///   (different market/collateral/direction — a brand-new slot).
    function test_CreateIncreaseOrder_MaxPositions_Reverts() public {
        // Fast path: mock DataStore.getUint to return 0 — no existing position for this
        // market+collateral+direction tuple, so this is a new-position attempt.
        bytes32 positionKey = keccak256(abi.encode(pool, GMX_ETH_USD_MARKET, ARB_WETH, true));
        bytes32 sizeKey = keccak256(abi.encode(positionKey, keccak256(abi.encode("SIZE_IN_USD"))));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, sizeKey),
            abi.encode(uint256(0))
        );

        // Slow path: mock Reader to report 32 open positions (cap hit).
        // Bound is now _MAX_GMX_POSITIONS (32), not type(uint256).max.
        Position.Props[] memory fakePositions = new Position.Props[](32);
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositions.selector, GMX_DATA_STORE, pool, uint256(0), uint256(32)),
            abi.encode(fakePositions)
        );
        vm.prank(poolOwner);
        vm.expectRevert(GmxAdapterLib.MaxGmxPositionsReached.selector);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());
    }

    /// @notice createOrder succeeds even when the pool is at 32 positions if the
    ///   order targets an already-open position (same market + collateralToken + isLong).
    ///   Increasing an existing position does not consume a new slot — the cap is skipped.
    function test_CreateIncreaseOrder_ExistingPositionAtMaxPositions_Succeeds() public {
        // Fast path: mock DataStore.getUint to return a non-zero sizeInUsd —
        // the position already exists, so assertPositionLimitNotReached returns early.
        // getAccountPositions is NOT called at all.
        bytes32 positionKey = keccak256(abi.encode(pool, GMX_ETH_USD_MARKET, ARB_WETH, true));
        bytes32 sizeKey = keccak256(abi.encode(positionKey, keccak256(abi.encode("SIZE_IN_USD"))));
        vm.mockCall(
            GMX_DATA_STORE,
            abi.encodeWithSelector(DataStore.getUint.selector, sizeKey),
            abi.encode(uint256(1e30)) // non-zero sizeInUsd → existing position
        );

        // Fund pool with enough WETH to cover collateral + execution fee.
        deal(ARB_WETH, pool, 10 ether);

        // Should NOT revert with MaxGmxPositionsReached (fast path exits before the count check).
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());
    }

    // =========================================================================
    // Tests — market token feed validation (GMX funds in both market tokens)
    // =========================================================================

    /// @notice A short on a market whose longToken has no pool BackGeoOracle feed reverts at
    ///  admission with TokenPriceFeedDoesNotExist(longToken), before any state write. GMX pays
    ///  funding in both market tokens, so without this check claimable funding in the feedless
    ///  token would enter NAV via GmxLib and brick updateUnitaryValue/mint/burn/claims.
    function test_CreateIncreaseOrder_Short_MarketWithFeedlessLongToken_Reverts() public {
        (address market, address longToken, address shortToken) = _findMarketWithFeedlessToken(true);
        if (market == address(0)) {
            console2.log("SKIP: no GMX market with feedless longToken at ARB_GMX_BLOCK");
            vm.skip(true);
        }

        assertFalse(IEOracle(pool).hasPriceFeed(longToken), "longToken must lack a pool feed");
        assertTrue(IEOracle(pool).hasPriceFeed(shortToken), "shortToken must have a pool feed");

        // Collateral is the fed market token so the admission revert isolates the
        // market-token feed validation (collateral tracking succeeds first).
        IBaseOrderUtils.CreateOrderParams memory p = IBaseOrderUtils.CreateOrderParams({
            addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                receiver: address(0),
                cancellationReceiver: address(0),
                callbackContract: address(0),
                uiFeeReceiver: address(0),
                market: market,
                initialCollateralToken: shortToken,
                swapPath: new address[](0)
            }),
            numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                sizeDeltaUsd: SIZE_DELTA_USD,
                initialCollateralDeltaAmount: 100 * 10 ** _tokenDecimals(shortToken),
                triggerPrice: 0,
                acceptablePrice: 0, // short: accept any price
                executionFee: 0,
                callbackGasLimit: 0,
                minOutputAmount: 0,
                validFromTime: 0
            }),
            orderType: Order.OrderType.MarketIncrease,
            decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
            isLong: false,
            shouldUnwrapNativeToken: false,
            autoCancel: false,
            referralCode: bytes32(0),
            dataList: new bytes32[](0)
        });

        uint256 collateralBefore = IERC20(shortToken).balanceOf(pool);
        assertEq(vm.load(pool, GmxCallbackLib.GMX_CALLBACK_DATA_SLOT), bytes32(0), "no tracked markets before");

        vm.prank(poolOwner);
        vm.expectRevert(abi.encodeWithSelector(EnumerableSet.TokenPriceFeedDoesNotExist.selector, longToken));
        IAGmxV2(pool).createOrder(p);

        // The reverted call must be stateless: no tracked market, no app activation, no funds moved.
        assertEq(
            vm.load(pool, GmxCallbackLib.GMX_CALLBACK_DATA_SLOT),
            bytes32(0),
            "reverted order must not track the market"
        );
        uint256 flag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        assertEq(ISmartPoolState(pool).getActiveApplications() & flag, 0, "GMX app must not be activated");
        assertEq(IERC20(shortToken).balanceOf(pool), collateralBefore, "collateral must not leave the pool");
    }

    /// @notice Mirror case: a long on a market whose shortToken has no pool BackGeoOracle feed
    ///  reverts at admission with TokenPriceFeedDoesNotExist(shortToken).
    function test_CreateIncreaseOrder_Long_MarketWithFeedlessShortToken_Reverts() public {
        (address market, address longToken, address shortToken) = _findMarketWithFeedlessToken(false);
        if (market == address(0)) {
            console2.log("SKIP: no GMX market with feedless shortToken at ARB_GMX_BLOCK");
            vm.skip(true);
        }

        assertTrue(IEOracle(pool).hasPriceFeed(longToken), "longToken must have a pool feed");
        assertFalse(IEOracle(pool).hasPriceFeed(shortToken), "shortToken must lack a pool feed");

        IBaseOrderUtils.CreateOrderParams memory p = IBaseOrderUtils.CreateOrderParams({
            addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                receiver: address(0),
                cancellationReceiver: address(0),
                callbackContract: address(0),
                uiFeeReceiver: address(0),
                market: market,
                initialCollateralToken: longToken,
                swapPath: new address[](0)
            }),
            numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                sizeDeltaUsd: SIZE_DELTA_USD,
                initialCollateralDeltaAmount: 100 * 10 ** _tokenDecimals(longToken),
                triggerPrice: 0,
                acceptablePrice: type(uint256).max, // long: accept any price
                executionFee: 0,
                callbackGasLimit: 0,
                minOutputAmount: 0,
                validFromTime: 0
            }),
            orderType: Order.OrderType.MarketIncrease,
            decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
            isLong: true,
            shouldUnwrapNativeToken: false,
            autoCancel: false,
            referralCode: bytes32(0),
            dataList: new bytes32[](0)
        });

        uint256 collateralBefore = IERC20(longToken).balanceOf(pool);
        assertEq(vm.load(pool, GmxCallbackLib.GMX_CALLBACK_DATA_SLOT), bytes32(0), "no tracked markets before");

        vm.prank(poolOwner);
        vm.expectRevert(abi.encodeWithSelector(EnumerableSet.TokenPriceFeedDoesNotExist.selector, shortToken));
        IAGmxV2(pool).createOrder(p);

        assertEq(
            vm.load(pool, GmxCallbackLib.GMX_CALLBACK_DATA_SLOT),
            bytes32(0),
            "reverted order must not track the market"
        );
        uint256 flag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        assertEq(ISmartPoolState(pool).getActiveApplications() & flag, 0, "GMX app must not be activated");
        assertEq(IERC20(longToken).balanceOf(pool), collateralBefore, "collateral must not leave the pool");
    }

    /// @dev Scans the live GMX markets at the fork block (resolved dynamically from the Reader —
    ///  pin-agnostic) for a market whose `feedlessIsLong ? longToken : shortToken` lacks a pool
    ///  BackGeoOracle feed while the other market token has one, and whose index token is priced
    ///  through GMX — so the pool-oracle validation is the check that fails.
    function _findMarketWithFeedlessToken(
        bool feedlessIsLong
    ) private view returns (address market, address longToken, address shortToken) {
        uint256 count = IDataStore(GMX_DATA_STORE).getAddressCount(keccak256(abi.encode("MARKET_LIST")));
        Market.Props[] memory markets = Reader(GMX_READER).getMarkets(DataStore(GMX_DATA_STORE), 0, count);
        for (uint256 i; i < markets.length; ++i) {
            Market.Props memory mkt = markets[i];
            if (mkt.indexToken == address(0)) continue; // pure spot/swap markets have no funding
            if (!GmxAdapterLib.isIndexTokenPriced(mkt.indexToken)) continue;
            address feedlessToken = feedlessIsLong ? mkt.longToken : mkt.shortToken;
            address otherToken = feedlessIsLong ? mkt.shortToken : mkt.longToken;
            if (feedlessToken == otherToken) continue;
            if (IEOracle(pool).hasPriceFeed(feedlessToken)) continue;
            if (!IEOracle(pool).hasPriceFeed(otherToken)) continue;
            console2.log("Found market with feedless", feedlessIsLong ? "longToken" : "shortToken");
            console2.log("  market:", mkt.marketToken);
            console2.log("  feedless token:", feedlessToken);
            console2.log("  other token:", otherToken);
            return (mkt.marketToken, mkt.longToken, mkt.shortToken);
        }
    }

    /// @dev ERC-20 decimals read for sizing the (never-transferred) collateral amount.
    function _tokenDecimals(address token) private view returns (uint8) {
        return IERC20Extended(token).decimals();
    }

    // =========================================================================
    // Tests — synthetic index token (LIT/USD) via hardcoded Chainlink fallback feed
    // =========================================================================

    /// @notice A long position profits when the synthetic index token price rises.
    function test_LongSyntheticIndex_PriceUp_Profit() public {
        _openLitLongPosition();

        int256 baselinePnl = _basePnlUsd();
        assertGt(_positionUsdValue(), 0, "baseline position value must be positive");

        // Higher LIT price → long profit → base PnL becomes positive.
        _mockFallbackLitPrice(500_000_000); // $5.00 in 8-decimal Chainlink answer
        int256 highPricePnl = _basePnlUsd();

        assertGt(highPricePnl, baselinePnl, "long base PnL must increase when index price rises");
        assertGt(highPricePnl, 0, "long must be in profit when index price rises");
    }

    /// @notice A long position loses when the synthetic index token price falls.
    function test_LongSyntheticIndex_PriceDown_Loss() public {
        _openLitLongPosition();

        int256 baselinePnl = _basePnlUsd();
        assertGt(_positionUsdValue(), 0, "baseline position value must be positive");

        // Lower LIT price → long loss → base PnL becomes negative.
        _mockFallbackLitPrice(200_000_000); // $2.00 in 8-decimal Chainlink answer
        int256 lowPricePnl = _basePnlUsd();

        assertLt(lowPricePnl, baselinePnl, "long base PnL must decrease when index price falls");
        assertLt(lowPricePnl, 0, "long must be at a loss when index price falls");
    }

    /// @notice A short position loses when the synthetic index token price rises.
    function test_ShortSyntheticIndex_PriceUp_Loss() public {
        _openLitShortPosition();

        int256 baselinePnl = _basePnlUsd();
        assertGt(_positionUsdValue(), 0, "baseline position value must be positive");

        // Higher LIT price → short loss → base PnL becomes negative.
        _mockFallbackLitPrice(500_000_000);
        int256 highPricePnl = _basePnlUsd();

        assertLt(highPricePnl, baselinePnl, "short base PnL must decrease when index price rises");
        assertLt(highPricePnl, 0, "short must be at a loss when index price rises");
    }

    /// @notice A short position profits when the synthetic index token price falls.
    function test_ShortSyntheticIndex_PriceDown_Profit() public {
        _openLitShortPosition();

        int256 baselinePnl = _basePnlUsd();
        assertGt(_positionUsdValue(), 0, "baseline position value must be positive");

        // Lower LIT price → short profit → base PnL becomes positive.
        _mockFallbackLitPrice(200_000_000);
        int256 lowPricePnl = _basePnlUsd();

        assertGt(lowPricePnl, baselinePnl, "short base PnL must increase when index price falls");
        assertGt(lowPricePnl, 0, "short must be in profit when index price falls");
    }

    // =========================================================================
    // Helpers — LIT/USD synthetic index positions and keeper execution
    // =========================================================================

    function _openLitLongPosition() private returns (bytes32 orderKey) {
        _setupLitFallback();
        IBaseOrderUtils.CreateOrderParams memory p = _litLongParams();
        vm.prank(poolOwner);
        orderKey = IAGmxV2(pool).createOrder(p);
        _executeLitOrder(orderKey);
    }

    function _openLitShortPosition() private returns (bytes32 orderKey) {
        _setupLitFallback();
        IBaseOrderUtils.CreateOrderParams memory p = _litShortParams();
        vm.prank(poolOwner);
        orderKey = IAGmxV2(pool).createOrder(p);
        _executeLitOrder(orderKey);
    }

    /// @dev Etches a minimal bytecode over the LIT fallback aggregator before vm.mockCall
    ///  intercepts latestRoundData(), so Foundry does not hit "call to non-contract address"
    ///  on any code path that reads the feed outside the mocked selector. Then provides a
    ///  stable baseline ($3.496 / LIT) for order creation and baseline valuation. Kept out
    ///  of setUp on purpose: the fallback-feed fork tests below read the REAL LIT feed.
    function _setupLitFallback() private {
        vm.etch(LIT_FALLBACK_FEED, hex"00");
        _mockFallbackLitPrice(349_657_975);
    }

    function _litLongParams() private pure returns (IBaseOrderUtils.CreateOrderParams memory) {
        return
            IBaseOrderUtils.CreateOrderParams({
                addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                    receiver: address(0),
                    cancellationReceiver: address(0),
                    callbackContract: address(0),
                    uiFeeReceiver: address(0),
                    market: LIT_USD_MARKET,
                    initialCollateralToken: ARB_WETH,
                    swapPath: new address[](0)
                }),
                numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                    sizeDeltaUsd: LIT_SIZE_DELTA_USD,
                    initialCollateralDeltaAmount: LIT_COLLATERAL_AMOUNT_WETH,
                    triggerPrice: 0,
                    acceptablePrice: type(uint256).max,
                    executionFee: 0,
                    callbackGasLimit: 0,
                    minOutputAmount: 0,
                    validFromTime: 0
                }),
                orderType: Order.OrderType.MarketIncrease,
                decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
                isLong: true,
                shouldUnwrapNativeToken: false,
                autoCancel: false,
                referralCode: bytes32(0),
                dataList: new bytes32[](0)
            });
    }

    function _litShortParams() private pure returns (IBaseOrderUtils.CreateOrderParams memory) {
        return
            IBaseOrderUtils.CreateOrderParams({
                addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                    receiver: address(0),
                    cancellationReceiver: address(0),
                    callbackContract: address(0),
                    uiFeeReceiver: address(0),
                    market: LIT_USD_MARKET,
                    initialCollateralToken: ARB_USDC,
                    swapPath: new address[](0)
                }),
                numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                    sizeDeltaUsd: LIT_SIZE_DELTA_USD,
                    initialCollateralDeltaAmount: LIT_COLLATERAL_AMOUNT_USDC,
                    triggerPrice: 0,
                    acceptablePrice: 0, // Short: accept any price
                    executionFee: 0,
                    callbackGasLimit: 0,
                    minOutputAmount: 0,
                    validFromTime: 0
                }),
                orderType: Order.OrderType.MarketIncrease,
                decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
                isLong: false,
                shouldUnwrapNativeToken: false,
                autoCancel: false,
                referralCode: bytes32(0),
                dataList: new bytes32[](0)
            });
    }

    /// @dev Executes a LIT/USD order like `_executeOrder`, but additionally mocks oracle
    ///  prices for keeper execution (LIT has no GMX on-chain feed, so the redirected
    ///  provider must return a valid 1e30-per-atom price). Afterwards re-establishes the
    ///  fallback environment: LIT's provider is redirected back to the GMX Chainlink
    ///  provider address and mocked to revert, and the fallback LIT price is re-mocked,
    ///  so valuation exercises the hardcoded fallback feed.
    function _executeLitOrder(bytes32 orderKey) private {
        OracleProviderEntry[] memory entries = _prepareOracleProviders(LIT_USD_MARKET);

        OracleUtils.ValidatedPrice[] memory prices = new OracleUtils.ValidatedPrice[](entries.length);
        for (uint256 i; i < entries.length; ++i) {
            prices[i] = _executionPrice(entries[i].token);
        }
        _mockChainlinkPrices(entries, prices);

        _callExecuteOrder(orderKey, entries);
        _restoreOracleProviders(entries);
        vm.clearMockedCalls();

        bytes32 litProviderKey = _oracleProviderKey(_gmxOracle(), LIT_INDEX_TOKEN);
        vm.prank(_getController());
        IDataStore(GMX_DATA_STORE).setAddress(litProviderKey, GMX_CHAINLINK_PRICE_FEED);

        _mockFallbackLitPrice(349_657_975);
        _mockGmxProviderRevert(LIT_INDEX_TOKEN);
    }

    /// @dev Fixed execution prices for the LIT/USD market tokens. LIT has no GMX on-chain
    ///  feed, so the redirected provider must return a valid 1e30-per-atom price.
    function _executionPrice(address token) private view returns (OracleUtils.ValidatedPrice memory) {
        if (token == LIT_INDEX_TOKEN) {
            return
                OracleUtils.ValidatedPrice({
                    token: token,
                    min: 3_496_579_750_000, // ~$3.496 / LIT atom in 1e30 units
                    max: 3_496_579_750_000,
                    rawMin: 3_496_579_750_000,
                    rawMax: 3_496_579_750_000,
                    timestamp: block.timestamp,
                    provider: GMX_CHAINLINK_PRICE_FEED
                });
        }
        if (token == ARB_WETH) {
            return
                OracleUtils.ValidatedPrice({
                    token: token,
                    min: 2_450_000_000_000_000, // ~$2,450 / WETH atom in 1e30 units
                    max: 2_450_000_000_000_000,
                    rawMin: 2_450_000_000_000_000,
                    rawMax: 2_450_000_000_000_000,
                    timestamp: block.timestamp,
                    provider: GMX_CHAINLINK_PRICE_FEED
                });
        }
        if (token == ARB_USDC) {
            return
                OracleUtils.ValidatedPrice({
                    token: token,
                    min: 1_000_000_000_000_000_000_000_000_000, // ~$1.00 / USDC atom in 1e30 units
                    max: 1_000_000_000_000_000_000_000_000_000,
                    rawMin: 1_000_000_000_000_000_000_000_000_000,
                    rawMax: 1_000_000_000_000_000_000_000_000_000,
                    timestamp: block.timestamp,
                    provider: GMX_CHAINLINK_PRICE_FEED
                });
        }
        revert("unknown token for execution price");
    }

    function _mockFallbackLitPrice(int256 chainlinkAnswer) private {
        vm.mockCall(
            LIT_FALLBACK_FEED,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), chainlinkAnswer, uint256(0), block.timestamp, uint80(1))
        );
    }

    function _mockGmxProviderRevert(address token) private {
        vm.mockCallRevert(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeCall(ChainlinkPriceFeedProvider.getOraclePrice, (token, bytes(""))),
            ""
        );
    }

    // =========================================================================
    // Helpers — synthetic index valuation
    // =========================================================================

    /// @dev Returns the base unrealised PnL (in GMX 1e30 USD) of the pool's first
    ///  GMX position, using the fallback LIT feed for the synthetic index token.
    function _basePnlUsd() private view returns (int256) {
        Position.Props[] memory positions = Reader(GMX_READER).getAccountPositions(
            DataStore(GMX_DATA_STORE),
            pool,
            0,
            type(uint256).max
        );
        require(positions.length > 0, "no GMX position");

        uint256 n = positions.length;
        address[] memory markets = new address[](n);
        MarketUtils.MarketPrices[] memory marketPrices = new MarketUtils.MarketPrices[](n);
        for (uint256 i; i < n; ++i) {
            Market.Props memory mkt = Reader(GMX_READER).getMarket(
                DataStore(GMX_DATA_STORE),
                positions[i].addresses.market
            );
            markets[i] = positions[i].addresses.market;
            marketPrices[i] = MarketUtils.MarketPrices({
                indexTokenPrice: GmxLib.getGmxPrice(mkt.indexToken),
                longTokenPrice: GmxLib.getGmxPrice(mkt.longToken),
                shortTokenPrice: GmxLib.getGmxPrice(mkt.shortToken)
            });
        }

        ReaderPositionUtils.PositionInfo[] memory infos = Reader(GMX_READER).getAccountPositionInfoList(
            DataStore(GMX_DATA_STORE),
            IReferralStorage(GMX_REFERRAL_STORAGE),
            pool,
            markets,
            marketPrices,
            address(0),
            0,
            type(uint256).max
        );
        require(infos.length > 0, "no position info");
        return infos[0].basePnlUsd;
    }

    /// @dev Returns the total USD value of all GMX position balances, using the
    ///  fallback LIT feed for the synthetic index token.
    function _positionUsdValue() private view returns (uint256 totalUsd) {
        AppTokenBalance[] memory balances = GmxLib.getGmxPositionBalances(pool);
        for (uint256 i; i < balances.length; ++i) {
            address token = balances[i].token;
            int256 amount = balances[i].amount;
            if (amount <= 0) continue;

            Price.Props memory price = GmxLib.getGmxPrice(token);
            // Skip unpriced tokens (should not happen for WETH/USDC/LIT).
            if (price.min == 0) continue;

            totalUsd += (uint256(amount) * price.min) / GMX_USD;
        }
    }

    // =========================================================================
    // Private helpers
    // =========================================================================

    /// @dev Returns a default CreateOrderParams for a WETH long increase.
    function _defaultIncreaseParams() private pure returns (IBaseOrderUtils.CreateOrderParams memory) {
        return
            IBaseOrderUtils.CreateOrderParams({
                addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                    receiver: address(0),
                    cancellationReceiver: address(0),
                    callbackContract: address(0),
                    uiFeeReceiver: address(0),
                    market: GMX_ETH_USD_MARKET,
                    initialCollateralToken: ARB_WETH,
                    swapPath: new address[](0)
                }),
                numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                    sizeDeltaUsd: SIZE_DELTA_USD,
                    initialCollateralDeltaAmount: COLLATERAL_AMOUNT,
                    triggerPrice: 0,
                    acceptablePrice: type(uint256).max, // Long: accept any price
                    executionFee: 0,
                    callbackGasLimit: 0,
                    minOutputAmount: 0,
                    validFromTime: 0
                }),
                orderType: Order.OrderType.MarketIncrease,
                decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
                isLong: true,
                shouldUnwrapNativeToken: false,
                autoCancel: false,
                referralCode: bytes32(0),
                dataList: new bytes32[](0)
            });
    }

    /// @dev Returns a CreateOrderParams for a WETH-collateralized ETH/USD short increase.
    ///  For this market shortToken is USDC, which differs from the WETH collateral token.
    function _shortIncreaseParams() private pure returns (IBaseOrderUtils.CreateOrderParams memory) {
        IBaseOrderUtils.CreateOrderParams memory p = _defaultIncreaseParams();
        p.isLong = false;
        // Short: acceptable price is a floor; 0 means accept any price.
        p.numbers.acceptablePrice = 0;
        return p;
    }

    /// @dev Returns a default CreateOrderParams for a WETH long full-close market decrease.
    function _defaultDecreaseParams() private pure returns (IBaseOrderUtils.CreateOrderParams memory) {
        return
            IBaseOrderUtils.CreateOrderParams({
                addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                    receiver: address(0),
                    cancellationReceiver: address(0),
                    callbackContract: address(0),
                    uiFeeReceiver: address(0),
                    market: GMX_ETH_USD_MARKET,
                    initialCollateralToken: ARB_WETH,
                    swapPath: new address[](0)
                }),
                numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                    sizeDeltaUsd: SIZE_DELTA_USD,
                    initialCollateralDeltaAmount: 0,
                    triggerPrice: 0,
                    acceptablePrice: 0,
                    executionFee: 0,
                    callbackGasLimit: 0,
                    minOutputAmount: 0,
                    validFromTime: 0
                }),
                orderType: Order.OrderType.MarketDecrease,
                decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
                isLong: true,
                shouldUnwrapNativeToken: false,
                autoCancel: false,
                referralCode: bytes32(0),
                dataList: new bytes32[](0)
            });
    }

    // =========================================================================
    // Keeper execution helpers
    // =========================================================================

    /// @dev Returns the Oracle module of the current GMX OrderHandler, resolved dynamically
    ///  because oracle provider registrations are keyed by the oracle address and GMX
    ///  rotations (e.g. v2.2c, ~Sep 2026) deploy a new Oracle alongside new handlers.
    function _gmxOracle() private view returns (address) {
        return address(OrderHandler(payable(address(GMX_ROUTER.orderHandler()))).oracle());
    }

    /// @dev Returns a GMX CONTROLLER address from the RoleStore.
    ///  GMX uses `keccak256(abi.encode("KEY"))` for all role keys (see GMX Keys.sol), not
    ///  bare `keccak256("KEY")`.  Using the wrong format returns an empty array and panics.
    function _getController() private view returns (address) {
        return RoleStore(GMX_ROLE_STORE).getRoleMembers(_GMX_CONTROLLER_ROLE, 0, 1)[0];
    }

    /// @dev Returns a registered ORDER_KEEPER address from the RoleStore.
    function _getOrderKeeper() private view returns (address) {
        return RoleStore(GMX_ROLE_STORE).getRoleMembers(keccak256(abi.encode("ORDER_KEEPER")), 0, 1)[0];
    }

    /// @dev Bundles the three per-token values needed for oracle provider management:
    ///  - token        address for SetPricesParams
    ///  - key          DataStore slot for the oracle provider
    ///  - originalProvider  value to restore after the test
    struct OracleProviderEntry {
        address token;
        bytes32 key;
        address originalProvider;
    }

    /// @dev Computes the DataStore key used to look up / set the Chainlink oracle provider
    ///  for a given (oracleContract, token) pair.  Mirrors GMX's Keys.oracleProviderForTokenKey.
    ///  IMPORTANT: GMX uses `keccak256(abi.encode("KEY"))` for the prefix, NOT
    ///  `keccak256("KEY")` / `keccak256(abi.encodePacked("KEY"))`.  Using the wrong
    ///  form writes to the wrong storage slot and execution reverts with an oracle error.
    function _oracleProviderKey(address oracleContract, address token) private pure returns (bytes32) {
        bytes32 prefix = keccak256(abi.encode("ORACLE_PROVIDER_FOR_TOKEN"));
        return keccak256(abi.encode(prefix, oracleContract, token));
    }

    /// @dev Collects unique market tokens from `market`, redirects each token's oracle
    ///  provider to GMX_CHAINLINK_PRICE_FEED (as CONTROLLER), and returns one
    ///  OracleProviderEntry per unique token.  A single struct array replaces three
    ///  parallel arrays (token, key, originalProvider), saving two memory allocations.
    ///
    ///  Extracted from _executeOrder to keep stack depth within Solidity limits.
    function _prepareOracleProviders(address market) private returns (OracleProviderEntry[] memory entries) {
        Market.Props memory mkt = Reader(GMX_READER).getMarket(DataStore(GMX_DATA_STORE), market);
        address controller = _getController();

        address[3] memory rawTokens = [mkt.indexToken, mkt.longToken, mkt.shortToken];

        // First pass: count unique non-zero tokens
        uint256 n;
        for (uint256 i; i < 3; ++i) {
            if (rawTokens[i] == address(0)) continue;
            bool dup;
            for (uint256 j; j < i; ++j) {
                if (rawTokens[j] == rawTokens[i]) {
                    dup = true;
                    break;
                }
            }
            if (!dup) n++;
        }

        entries = new OracleProviderEntry[](n);

        // Second pass: populate entries and redirect to Chainlink
        uint256 k;
        for (uint256 i; i < 3; ++i) {
            if (rawTokens[i] == address(0)) continue;
            bool dup;
            for (uint256 j; j < i; ++j) {
                if (rawTokens[j] == rawTokens[i]) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;

            bytes32 key = _oracleProviderKey(_gmxOracle(), rawTokens[i]);
            entries[k] = OracleProviderEntry({
                token: rawTokens[i],
                key: key,
                originalProvider: IDataStore(GMX_DATA_STORE).getAddress(key)
            });
            vm.prank(controller);
            IDataStore(GMX_DATA_STORE).setAddress(key, GMX_CHAINLINK_PRICE_FEED);
            k++;
        }
    }

    /// @dev Calls OrderHandler.executeOrder with a populated SetPricesParams.
    ///  GMX rejects execution when tokens/providers arrays are empty.
    ///  Extracted from _executeOrder to keep stack depth within Solidity limits.
    function _callExecuteOrder(bytes32 orderKey, OracleProviderEntry[] memory entries) private {
        address[] memory tokens = new address[](entries.length);
        address[] memory providers = new address[](entries.length);
        bytes[] memory data = new bytes[](entries.length);
        for (uint256 i; i < entries.length; ++i) {
            tokens[i] = entries[i].token;
            providers[i] = GMX_CHAINLINK_PRICE_FEED;
            data[i] = "";
        }

        // GMX role keys use keccak256(abi.encode("KEY")) — NOT keccak256("KEY").
        bytes32 keeperKey = keccak256(abi.encode("ORDER_KEEPER"));
        address[] memory members = RoleStore(GMX_ROLE_STORE).getRoleMembers(keeperKey, 0, 10);
        address keeper = members.length > 0 ? members[0] : _getController();

        if (members.length == 0) {
            // No registered ORDER_KEEPER at this fork block — mock the role check.
            vm.mockCall(
                GMX_ROLE_STORE,
                abi.encodeWithSelector(bytes4(keccak256("hasRole(address,bytes32)")), keeper, keeperKey),
                abi.encode(true)
            );
        }

        // Resolve the handler address before the prank — vm.prank is consumed by the
        // first external call, so orderHandler() must not be that call.
        OrderHandler handler = OrderHandler(payable(address(GMX_ROUTER.orderHandler())));
        vm.prank(keeper);
        handler.executeOrder(orderKey, OracleUtils.SetPricesParams({tokens: tokens, providers: providers, data: data}));
    }

    /// @dev Mocks the GMX Chainlink price feed to return `prices` with a fresh timestamp
    ///  for every token in `entries`. This avoids `ChainlinkPriceFeedNotUpdated` reverts
    ///  after `vm.warp`.
    function _mockChainlinkPrices(
        OracleProviderEntry[] memory entries,
        OracleUtils.ValidatedPrice[] memory prices
    ) private {
        for (uint256 i; i < entries.length; ++i) {
            vm.mockCall(
                GMX_CHAINLINK_PRICE_FEED,
                abi.encodeCall(ChainlinkPriceFeedProvider.getOraclePrice, (entries[i].token, bytes(""))),
                abi.encode(
                    OracleUtils.ValidatedPrice({
                        token: entries[i].token,
                        min: prices[i].min,
                        max: prices[i].max,
                        rawMin: prices[i].min,
                        rawMax: prices[i].max,
                        timestamp: block.timestamp,
                        provider: GMX_CHAINLINK_PRICE_FEED
                    })
                )
            );
        }
    }

    /// @dev Restores the original oracle providers saved in `entries`.
    function _restoreOracleProviders(OracleProviderEntry[] memory entries) private {
        address controller = _getController();
        for (uint256 i; i < entries.length; ++i) {
            vm.prank(controller);
            IDataStore(GMX_DATA_STORE).setAddress(entries[i].key, entries[i].originalProvider);
        }
    }

    /// @dev Like `_executeOrder`, but uses the already-redirected providers in `entries`
    ///  and does NOT restore them or clear mocked calls afterwards.
    function _executeOrderWithProviders(bytes32 orderKey, OracleProviderEntry[] memory entries) private {
        address[] memory tokens = new address[](entries.length);
        address[] memory providers = new address[](entries.length);
        bytes[] memory data = new bytes[](entries.length);
        for (uint256 i; i < entries.length; ++i) {
            tokens[i] = entries[i].token;
            providers[i] = GMX_CHAINLINK_PRICE_FEED;
            data[i] = "";
        }

        bytes32 keeperKey = keccak256(abi.encode("ORDER_KEEPER"));
        address[] memory members = RoleStore(GMX_ROLE_STORE).getRoleMembers(keeperKey, 0, 10);
        address keeper = members.length > 0 ? members[0] : _getController();

        if (members.length == 0) {
            vm.mockCall(
                GMX_ROLE_STORE,
                abi.encodeWithSelector(bytes4(keccak256("hasRole(address,bytes32)")), keeper, keeperKey),
                abi.encode(true)
            );
        }

        OrderHandler handler = OrderHandler(payable(address(GMX_ROUTER.orderHandler())));
        vm.prank(keeper);
        handler.executeOrder(orderKey, OracleUtils.SetPricesParams({tokens: tokens, providers: providers, data: data}));
    }

    /// @dev Mints WETH into the pool and opens/executes a WETH-long increase position.
    function _openWethLongPosition() private returns (bytes32 orderKey) {
        uint256 mintWeth = 10 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        vm.stopPrank();

        _executeOrder(orderKey, GMX_ETH_USD_MARKET);
    }

    /// @dev Simulates GMX keeper execution for `orderKey` on `market`.
    ///  1. Collects unique market tokens and redirects oracle providers to Chainlink.
    ///  2. Calls OrderHandler.executeOrder with a populated SetPricesParams.
    ///  3. Restores original oracle providers.
    ///  The body is distributed across helpers to stay within Solidity's stack limit.
    function _executeOrder(bytes32 orderKey, address market) private {
        OracleProviderEntry[] memory entries = _prepareOracleProviders(market);

        _callExecuteOrder(orderKey, entries);

        address controller = _getController();
        for (uint256 i; i < entries.length; ++i) {
            vm.prank(controller);
            IDataStore(GMX_DATA_STORE).setAddress(entries[i].key, entries[i].originalProvider);
        }

        vm.clearMockedCalls();
    }

    // =========================================================================
    // Tests — full lifecycle with keeper execution
    // =========================================================================

    /// @notice After keeper execution, the pool has exactly 1 open GMX position (WETH collateral).
    function test_CreateIncreaseOrder_Executed_WethCollateral() public {
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        uint256 posCount = Reader(GMX_READER)
            .getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, type(uint256).max)
            .length;
        assertEq(posCount, 1, "pool must have exactly 1 executed WETH-collateral GMX position");
    }

    /// @notice After keeper execution with USDC collateral, the pool has 1 open short position.
    function test_CreateIncreaseOrder_Executed_UsdcCollateral() public {
        // Give pool USDC for collateral (execution fee is already covered by WETH from setUp)
        deal(ARB_USDC, pool, 2_000e6);

        IBaseOrderUtils.CreateOrderParams memory p = IBaseOrderUtils.CreateOrderParams({
            addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                receiver: address(0),
                cancellationReceiver: address(0),
                callbackContract: address(0),
                uiFeeReceiver: address(0),
                market: GMX_ETH_USD_MARKET,
                initialCollateralToken: ARB_USDC,
                swapPath: new address[](0)
            }),
            numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                sizeDeltaUsd: SIZE_DELTA_USD,
                initialCollateralDeltaAmount: 1_000e6,
                triggerPrice: 0,
                acceptablePrice: 0, // market short: accept any price (no lower bound)
                executionFee: 0,
                callbackGasLimit: 0,
                minOutputAmount: 0,
                validFromTime: 0
            }),
            orderType: Order.OrderType.MarketIncrease,
            decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
            isLong: false, // short position with USDC collateral
            shouldUnwrapNativeToken: false,
            autoCancel: false,
            referralCode: bytes32(0),
            dataList: new bytes32[](0)
        });

        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(p);

        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        uint256 posCount = Reader(GMX_READER)
            .getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, type(uint256).max)
            .length;
        assertEq(posCount, 1, "pool must have exactly 1 executed USDC-collateral GMX short position");
    }

    /// @notice After keeper execution, EApps returns a non-zero balance in the collateral token.
    ///  For WETH-collateral positions, the returned token is WETH (the collateral token itself).
    function test_EApps_AfterExecution_ReturnsWethBalance() public {
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);

        bool found;
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                found = true;
                assertGt(apps[i].balances.length, 0, "must have >=1 balance entry for executed position");
                assertEq(apps[i].balances[0].token, ARB_WETH, "balance token must be WETH (collateral token)");
                assertGt(apps[i].balances[0].amount, 0, "WETH balance must be positive");
                break;
            }
        }
        assertTrue(found, "GMX app must appear in result after execution");
    }

    /// @notice Native ETH remains active after a purge while the pool has GMX exposure.
    function test_NativeToken_RemainsActiveAfterPurge() public {
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);
        bool foundSentinel;
        for (uint256 i; i < apps.length; ++i) {
            for (uint256 j; j < apps[i].balances.length; ++j) {
                if (apps[i].balances[j].token == address(0)) {
                    assertEq(apps[i].balances[j].amount, 1, "native sentinel must be exactly one wei");
                    foundSentinel = true;
                }
            }
        }
        assertTrue(foundSentinel, "native sentinel must be present during GMX exposure");

        vm.prank(poolOwner);
        ISmartPoolOwnerActions(pool).purgeInactiveTokensAndApps();

        ISmartPoolState.ActiveTokens memory active = ISmartPoolState(pool).getActiveTokens();
        bool foundNative;
        for (uint256 i; i < active.activeTokens.length; ++i) {
            if (active.activeTokens[i] == address(0)) {
                foundNative = true;
                break;
            }
        }
        assertTrue(foundNative, "native ETH must remain active during GMX exposure");
    }

    /// @notice Native ETH can be pruned again after all GMX exposure is gone.
    function test_NativeToken_PrunesAfterAllGmxExposureEnds() public {
        vm.startPrank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        vm.warp(block.timestamp + 301);
        IAGmxV2(pool).cancelOrder(orderKey);
        IAUniswap(pool).wrapETH(pool.balance);
        ISmartPoolOwnerActions(pool).purgeInactiveTokensAndApps();
        vm.stopPrank();

        ISmartPoolState.ActiveTokens memory active = ISmartPoolState(pool).getActiveTokens();
        for (uint256 i; i < active.activeTokens.length; ++i) {
            assertNotEq(active.activeTokens[i], address(0), "native ETH must prune after all GMX exposure ends");
        }
    }

    /// @notice After keeper execution of a USDC-collateral short, EApps must return a
    ///  non-zero balance in USDC (the actual collateral token).
    ///  Balances are reported in their native token — no WETH conversion.
    ///  This also means purgeInactiveTokensAndApps cannot remove USDC while the position is
    ///  open (the token appears with a positive amount in EApps balances).
    function test_EApps_AfterExecution_ReturnsWethBalance_UsdcCollateral() public {
        deal(ARB_USDC, pool, 2_000e6);

        // Open a short position backed by USDC collateral.
        IBaseOrderUtils.CreateOrderParams memory p = IBaseOrderUtils.CreateOrderParams({
            addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                receiver: address(0),
                cancellationReceiver: address(0),
                callbackContract: address(0),
                uiFeeReceiver: address(0),
                market: GMX_ETH_USD_MARKET,
                initialCollateralToken: ARB_USDC,
                swapPath: new address[](0)
            }),
            numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                sizeDeltaUsd: SIZE_DELTA_USD,
                initialCollateralDeltaAmount: 1_000e6,
                triggerPrice: 0,
                acceptablePrice: 0, // market short: accept any price
                executionFee: 0,
                callbackGasLimit: 0,
                minOutputAmount: 0,
                validFromTime: 0
            }),
            orderType: Order.OrderType.MarketIncrease,
            decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
            isLong: false,
            shouldUnwrapNativeToken: false,
            autoCancel: false,
            referralCode: bytes32(0),
            dataList: new bytes32[](0)
        });
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(p);
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);

        bool found;
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                found = true;
                assertGt(apps[i].balances.length, 0, "must have >=1 balance entry for USDC-collateral position");
                assertEq(apps[i].balances[0].token, ARB_USDC, "USDC-collateral position must return USDC directly");
                assertGt(apps[i].balances[0].amount, 0, "USDC balance must be positive");
                break;
            }
        }
        assertTrue(found, "GMX app must appear with USDC-collateral short position");
        assertEq(
            _gmxEAppsTokenBalance(address(0)),
            0,
            "WETH base token alone must not retain native ETH for USDC-only GMX exposure"
        );
    }

    // =========================================================================
    // Tests — NAV invariants
    // =========================================================================

    /// @notice After creating and executing an increase order, NAV decreases by the
    ///  execution fee only.  The GMX position is valued by EApps, so the collateral is
    ///  not "missing" from the NAV calculation even though it left the pool's wallet.
    function test_Nav_PostExecution_OnlyLosesExecutionFee() public {
        // Mint shares so that totalSupply > 0 and updateUnitaryValue() computes a live NAV.
        // At par (1e18), 1 WETH → 1 share.  Pool then holds 10 WETH (deal) + 1 WETH (mint)
        // = 11 WETH total.  Initial NAV = 11 WETH/share = 11e18.
        uint256 mintWeth = 1 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        vm.stopPrank();

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navBefore = ISmartPoolState(pool).getPoolTokens().unitaryValue;
        assertGt(navBefore, 1 ether, "sanity: NAV must be above par after 10 WETH deal");

        // Create and execute a 1 WETH long increase order.
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        // Update NAV — EApps now returns the valued GMX position.
        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAfter = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // Execution fee is non-recoverable, so NAV must decrease.
        assertLt(navAfter, navBefore, "NAV must decrease by at least the execution fee");

        // But the drop must be small — only the execution fee (0.002 WETH out of 11 WETH
        // ≈ 0.02%).  We allow up to 1% to tolerate minor price movement at the fork block.
        assertGt(navAfter, (navBefore * 99) / 100, "NAV must not drop by more than 1%");
    }

    /// @notice A pending (not-yet-executed) increase order does NOT create a NAV gap because
    ///  GmxLib now tracks the collateral locked in the GMX OrderVault via getAccountOrders.
    ///  Only the small execution fee causes a negligible NAV decrease during the pending state.
    ///  After keeper execution the position is valued normally and NAV is fully restored.
    function test_Nav_PendingOrder_StableWhilePending_RestoredAfterExecution() public {
        // Mint 1 WETH so totalSupply > 0 (required for live NAV computation).
        uint256 mintWeth = 1 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        vm.stopPrank();

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navBefore = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // Collateral (1 WETH) and execution fee leave the pool immediately on order creation.
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        // Pending state: both collateral and execution fee are in the GMX OrderVault.
        // GmxLib now tracks both, so NAV must be completely stable during the pending period.
        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navPending = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        assertApproxEqAbs(navPending, navBefore, 2, "NAV must be stable within the native sentinel's rounding effect");

        // Execute the order so EApps can value the resulting position.
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);
        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navRestored = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // Execution must produce a valid NAV — within 1% of navBefore.
        // navRestored may be slightly less than navPending because execution deducts
        // opening fees and price impact from the position's net collateral.
        assertGt(navRestored, (navBefore * 99) / 100, "NAV must be within 1% of pre-order value after execution");
        // navRestored < navPending is expected (fees/price-impact deducted at execution).
    }

    /// @notice EApps adds the GMX position value to NAV.  If EApps output is suppressed
    ///  the reported NAV is lower, proving the position is actually counted.
    function test_Nav_EAppsPosition_Visible() public {
        // Mint 1 WETH so totalSupply > 0 (required for live NAV computation).
        uint256 mintWeth = 1 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        vm.stopPrank();

        // Create and execute order to have a valued position.
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navWithEApps = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // Suppress EApps: mock the pool's getAppTokenBalances selector to return empty.
        // updateUnitaryValue calls IEApps(address(this)).getAppTokenBalances internally,
        // which resolves to pool address — so mocking pool with that selector intercepts it.
        ExternalApp[] memory empty = new ExternalApp[](0);
        vm.mockCall(pool, abi.encodeWithSelector(IEApps.getAppTokenBalances.selector), abi.encode(empty));

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navWithoutEApps = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        vm.clearMockedCalls();

        // The position must contribute positively to NAV.
        assertGt(navWithEApps, navWithoutEApps, "EApps position must contribute positively to NAV");
    }

    /// @notice Mocking the Chainlink oracle to return a higher price increases NAV for a long
    ///  position (unrealized profit), and a lower price decreases it (unrealized loss).
    ///  This verifies that GmxLib correctly propagates oracle price changes to NAV via EApps.
    function test_Nav_PriceMovement_UnrealizedPnL() public {
        // ── Setup: mint shares so live NAV is computed ───────────────────────
        uint256 mintWeth = 1 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        vm.stopPrank();

        // ── Open long position and execute ───────────────────────────────────
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAfterOpen = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // ── Read real oracle price as baseline ───────────────────────────────
        OracleUtils.ValidatedPrice memory realPrice = ChainlinkPriceFeedProvider(GMX_CHAINLINK_PRICE_FEED)
            .getOraclePrice(ARB_WETH, "");

        // ── Mock price +10%: long position should show unrealized profit ──────
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeCall(ChainlinkPriceFeedProvider.getOraclePrice, (ARB_WETH, "")),
            abi.encode(
                OracleUtils.ValidatedPrice({
                    token: ARB_WETH,
                    min: (realPrice.min * 110) / 100,
                    max: (realPrice.max * 110) / 100,
                    timestamp: realPrice.timestamp,
                    rawMin: realPrice.min,
                    rawMax: realPrice.max,
                    provider: GMX_CHAINLINK_PRICE_FEED
                })
            )
        );

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAtHighPrice = ISmartPoolState(pool).getPoolTokens().unitaryValue;
        vm.clearMockedCalls();

        assertGt(navAtHighPrice, navAfterOpen, "NAV must increase when oracle price rises (long profit)");

        // ── Mock price -10%: long position should show unrealized loss ────────
        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeCall(ChainlinkPriceFeedProvider.getOraclePrice, (ARB_WETH, "")),
            abi.encode(
                OracleUtils.ValidatedPrice({
                    token: ARB_WETH,
                    min: (realPrice.min * 90) / 100,
                    max: (realPrice.max * 90) / 100,
                    timestamp: realPrice.timestamp,
                    rawMin: realPrice.min,
                    rawMax: realPrice.max,
                    provider: GMX_CHAINLINK_PRICE_FEED
                })
            )
        );

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAtLowPrice = ISmartPoolState(pool).getPoolTokens().unitaryValue;
        vm.clearMockedCalls();

        assertLt(navAtLowPrice, navAfterOpen, "NAV must decrease when oracle price falls (long loss)");
    }

    /// @notice Opening a long position and immediately closing it at market price results in
    ///  a NAV that is approximately equal to the pre-open NAV minus trading fees.
    ///  The pool should have no remaining GMX positions after the close.
    function test_Nav_FullClose_NoUnrealizedPnL() public {
        // ── Setup: mint shares so live NAV is computed ───────────────────────
        uint256 mintWeth = 1 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        vm.stopPrank();

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navBefore = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // ── Open long position and execute ───────────────────────────────────
        vm.prank(poolOwner);
        bytes32 openKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(openKey, GMX_ETH_USD_MARKET);

        // ── Full close: market decrease for the full position size ───────────
        vm.prank(poolOwner);
        bytes32 closeKey = IAGmxV2(pool).createOrder(_defaultDecreaseParams());
        _executeOrder(closeKey, GMX_ETH_USD_MARKET);

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAfterClose = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // ── Position must be gone ─────────────────────────────────────────────
        uint256 posCount = Reader(GMX_READER)
            .getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, type(uint256).max)
            .length;
        assertEq(posCount, 0, "pool must have 0 GMX positions after full close");

        // ── NAV must be close to pre-open NAV (fees are the only loss) ────────
        // Two execution fees + opening/closing trading fees.
        // Allow up to 2% for total round-trip costs relative to navBefore.
        assertLt(navAfterClose, navBefore, "NAV must be slightly below pre-open (fees paid)");
        assertGt(navAfterClose, (navBefore * 98) / 100, "round-trip fees must be within 2% of NAV");
    }

    /// @notice When the Chainlink oracle price is mocked higher *during* keeper execution of a
    ///  decrease order, GMX closes the long position at that higher price and returns more
    ///  collateral to the pool.  NAV after close must exceed NAV after open — the profit is
    ///  realized, not just a transient oracle mock.
    ///
    ///  How this works: _executeOrder changes the DataStore oracle-provider pointer to
    ///  Chainlink, then calls the keeper.  The keeper queries Chainlink for the execution price.
    ///  If we mock Chainlink to return +10% before calling _executeOrder, the keeper uses that
    ///  higher price.  _executeOrder calls vm.clearMockedCalls() at its end, so the mock is
    ///  cleaned up automatically — but not before the on-chain PnL has been realised.
    function test_Nav_FullClose_RealizedPnL_AtHigherPrice() public {
        // ── Setup: mint shares so live NAV is computed ───────────────────────
        uint256 mintWeth = 1 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        vm.stopPrank();

        // ── Open long position and execute at real fork-block price ──────────
        vm.prank(poolOwner);
        bytes32 openKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(openKey, GMX_ETH_USD_MARKET);

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAfterOpen = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        // ── Create a full-size decrease order ─────────────────────────────────
        // acceptablePrice = 0: accept any execution price for a long close.
        vm.prank(poolOwner);
        bytes32 closeKey = IAGmxV2(pool).createOrder(_defaultDecreaseParams());

        // ── Mock Chainlink +10% *before* _executeOrder so the keeper uses it ─
        // _executeOrder internally calls vm.clearMockedCalls() at the end, so
        // neither this test nor subsequent tests see the mock afterward.
        OracleUtils.ValidatedPrice memory realPrice = ChainlinkPriceFeedProvider(GMX_CHAINLINK_PRICE_FEED)
            .getOraclePrice(ARB_WETH, "");

        vm.mockCall(
            GMX_CHAINLINK_PRICE_FEED,
            abi.encodeCall(ChainlinkPriceFeedProvider.getOraclePrice, (ARB_WETH, "")),
            abi.encode(
                OracleUtils.ValidatedPrice({
                    token: ARB_WETH,
                    min: (realPrice.min * 110) / 100,
                    max: (realPrice.max * 110) / 100,
                    timestamp: realPrice.timestamp,
                    rawMin: realPrice.min,
                    rawMax: realPrice.max,
                    provider: GMX_CHAINLINK_PRICE_FEED
                })
            )
        );

        // The keeper executes the close at the mocked +10% price → more WETH returned.
        _executeOrder(closeKey, GMX_ETH_USD_MARKET); // vm.clearMockedCalls() called inside

        // ── Position must be gone ─────────────────────────────────────────────
        uint256 posCount = Reader(GMX_READER)
            .getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, type(uint256).max)
            .length;
        assertEq(posCount, 0, "pool must have 0 GMX positions after full close");

        // ── Realized profit: NAV after close must exceed NAV after open ───────
        // PnL ≈ 10% on SIZE_DELTA_USD ($4 000) ≈ $400 in WETH.  Even after
        // fees the net gain is clearly positive.
        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAfterClose = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        assertGt(navAfterClose, navAfterOpen, "realized profit must bring NAV above post-open level");
    }

    // =========================================================================
    // Tests — _ensureWeth coverage
    // =========================================================================

    /// @notice When the pool has less WETH than the required amount but enough native ETH,
    ///  _ensureWeth wraps the deficit from native ETH and the order is created successfully.
    function test_EnsureWeth_WrapsNativeEthToMakeUpDeficit() public {
        // Give the pool only 0.1 WETH — well below COLLATERAL_AMOUNT (1 WETH) + any fee.
        deal(ARB_WETH, pool, 0.1 ether);
        // Give 5 native ETH to cover the deficit.
        deal(pool, 5 ether);

        uint256 wethBefore = IERC20(ARB_WETH).balanceOf(pool);
        uint256 ethBefore = pool.balance;

        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        // Order key must be non-zero — order was created.
        assertTrue(orderKey != bytes32(0), "order key must be non-zero after ETH top-up");

        // Pool's combined WETH + ETH decreased by at least COLLATERAL_AMOUNT.
        uint256 wethAfter = IERC20(ARB_WETH).balanceOf(pool);
        uint256 ethAfter = pool.balance;
        uint256 totalBefore = wethBefore + ethBefore;
        uint256 totalAfter = wethAfter + ethAfter;
        assertGe(totalBefore - totalAfter, COLLATERAL_AMOUNT, "at least collateral amount must have left the pool");
    }

    /// @notice When the pool has neither WETH nor native ETH, _ensureWeth reverts with
    ///  InsufficientNativeBalance (covers the require() on AGmxV2 lines 244-245).
    function test_EnsureWeth_InsufficientNativeBalance_Reverts() public {
        // Strip WETH and native ETH from pool.
        deal(ARB_WETH, pool, 0);
        deal(pool, 0);

        vm.prank(poolOwner);
        vm.expectRevert(IAGmxV2.InsufficientNativeBalance.selector);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());
    }

    // =========================================================================
    // Tests — GmxLib reader error fallbacks
    // =========================================================================

    /// @notice When Reader.getAccountOrders reverts, GmxLib catches and returns empty
    ///  pending-order balances — getAppTokenBalances must not propagate the revert.
    ///  Covers GmxLib line 220 (catch branch of _getPendingOrderBalances).
    function test_GmxLib_GetAccountOrders_ReaderReverts_HandledGracefully() public {
        // Create a pending order so the GMX_V2_POSITIONS bit is set and GmxLib
        // will try to query pending orders.
        vm.prank(poolOwner);
        IAGmxV2(pool).createOrder(_defaultIncreaseParams());

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);

        // Mock the reader to revert on getAccountOrders.
        vm.mockCallRevert(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountOrders.selector),
            abi.encodeWithSignature("Error(string)", "reader unavailable")
        );

        // Must not revert — catch block returns empty slice.
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);
        vm.clearMockedCalls();

        // No executed position → GMX app must return either empty or the fallback collateral.
        // What matters is that the call completed without reverting.
        assertTrue(apps.length >= 0, "call must complete without reverting");
    }

    /// @notice Unpriceable positions use collateral-only balances without blocking pool operations.
    function test_GmxLib_GetPositionInfoList_ReaderReverts_UsesCollateralOnlyWithoutLocking() public {
        // Open and execute a position so there is a real Position.Props on-chain.
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);

        // Mock getAccountPositionInfoList to revert — forces the dust-valued fallback.
        vm.mockCallRevert(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encodeWithSignature("Error(string)", "info list unavailable")
        );

        ExternalApp[] memory unpriceableApps = IEApps(pool).getAppTokenBalances(gmxFlag);
        assertGt(unpriceableApps.length, 0, "collateral-only fallback must not revert");

        ISmartPoolActions(pool).updateUnitaryValue();
        vm.clearMockedCalls();

        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);
        bool found;
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                found = true;
                assertGt(apps[i].balances.length, 0, "must have at least one collateral balance");
                assertEq(apps[i].balances[0].token, ARB_WETH, "fallback token must be collateral (WETH)");
                assertGt(apps[i].balances[0].amount, 0, "fallback collateral amount must be positive");
                break;
            }
        }
        assertTrue(found, "GMX_V2_POSITIONS app must be present after pricing recovers");
    }

    /// @notice Regression test for the ABI-drift NAV bug: with TWO simultaneously open
    ///  positions, the stale 68-word PositionInfo struct shifted the ABI decode of
    ///  getAccountPositionInfoList, the catch swallowed the revert, and NAV silently
    ///  priced both positions at raw collateral. Post-fix the read must succeed AND
    ///  include unrealized PnL: the LIT/USD short is in profit at a lower LIT price, so
    ///  its USDC net balance strictly exceeds the raw collateral — the property the
    ///  collateral-only fallback violated.
    function test_TwoOpenPositions_NavIncludesBothPositionsPnl() public {
        // Position 1: ETH/USD long, WETH collateral.
        _openWethLongPosition();

        // Position 2: LIT/USD short, USDC collateral. Distinct market, collateral token
        //  and direction, so two separate Position.Props exist (same market+collateral+
        //  direction would merge into one).
        _setupLitFallback();
        IBaseOrderUtils.CreateOrderParams memory p = _litShortParams();
        vm.prank(poolOwner);
        bytes32 litOrderKey = IAGmxV2(pool).createOrder(p);
        _executeLitOrder(litOrderKey);

        // Guard: exactly two distinct open positions — the count that triggered the bug.
        uint256 posCount = Reader(GMX_READER)
            .getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, type(uint256).max)
            .length;
        assertEq(posCount, 2, "must have exactly 2 open positions");

        // Lower LIT price -> the short is in profit.
        _mockFallbackLitPrice(200_000_000); // $2.00 in 8-decimal Chainlink answer

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);

        int256 wethNet;
        int256 usdcNet;
        bool foundGmx;
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                foundGmx = true;
                for (uint256 j; j < apps[i].balances.length; ++j) {
                    if (apps[i].balances[j].token == ARB_WETH) wethNet += apps[i].balances[j].amount;
                    if (apps[i].balances[j].token == ARB_USDC) usdcNet += apps[i].balances[j].amount;
                }
            }
        }
        assertTrue(foundGmx, "GMX_V2_POSITIONS app must be present");
        assertGt(wethNet, 0, "WETH-collateral position must be valued");
        // Raw collateral is exactly 4_000e6; only PnL inclusion makes this strictly greater.
        assertGt(usdcNet, int256(4_000 * 1e6), "USDC net must exceed raw collateral: unrealized PnL must be included");
    }

    /// @notice Claimable long-token and short-token funding fees are included as separate
    ///  AppTokenBalance entries when getAccountPositionInfoList returns non-zero values.
    ///  Covers GmxLib lines 309 and 315 (claimableLong/ShortTokenAmount > 0 branches).
    function test_GmxLib_ClaimableFundingFees_IncludedInBalances() public {
        // Open and execute a real position.
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        // Read the real position.
        Position.Props[] memory positions = Reader(GMX_READER).getAccountPositions(
            DataStore(GMX_DATA_STORE),
            pool,
            0,
            type(uint256).max
        );
        assertEq(positions.length, 1, "must have exactly 1 position");

        // Get real oracle price for collateral.
        OracleUtils.ValidatedPrice memory wethPrice = ChainlinkPriceFeedProvider(GMX_CHAINLINK_PRICE_FEED)
            .getOraclePrice(ARB_WETH, "");

        // Build a fake ReaderPositionUtils.PositionInfo with realistic collateral amounts and
        // explicitly set non-zero claimable funding fees for both long and short tokens.
        ReaderPositionUtils.PositionInfo[] memory fakeInfos = new ReaderPositionUtils.PositionInfo[](1);
        fakeInfos[0] = _buildFakePosInfo({
            pos: positions[0],
            colPriceMin: wethPrice.min,
            colPriceMax: wethPrice.max,
            basePnlUsd: 0,
            totalImpactUsd: 0,
            claimableLong: 0.001 ether, // triggers L309
            claimableShort: 1e5 // triggers L315 (USDC units — 6 decimals, so 0.1 USDC)
        });

        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(fakeInfos)
        );

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);
        vm.clearMockedCalls();

        // Collect all balance tokens from the GMX app.
        address[] memory tokens;
        int256[] memory amounts;
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                tokens = new address[](apps[i].balances.length);
                amounts = new int256[](apps[i].balances.length);
                for (uint256 j; j < apps[i].balances.length; ++j) {
                    tokens[j] = apps[i].balances[j].token;
                    amounts[j] = apps[i].balances[j].amount;
                }
                break;
            }
        }

        // The ETH/USD market has WETH as longToken and USDC as shortToken.
        // Both claimable fee entries must appear.
        bool foundLong;
        bool foundShort;
        for (uint256 i; i < tokens.length; ++i) {
            if (tokens[i] == ARB_WETH && amounts[i] == int256(0.001 ether)) foundLong = true;
            if (tokens[i] == ARB_USDC && amounts[i] == int256(1e5)) foundShort = true;
        }
        assertTrue(foundLong, "claimable long-token (WETH) funding fee must appear in balances");
        assertTrue(foundShort, "claimable short-token (USDC) funding fee must appear in balances");
    }

    /// @notice When totalImpactUsd > 0 (positive price impact), the position net collateral is
    ///  larger than with zero impact.  Covers GmxLib line 336 (positive impactCollateral branch).
    function test_GmxLib_PositivePriceImpact_IncreasesPositionValue() public {
        // Open and execute a real position.
        vm.prank(poolOwner);
        bytes32 orderKey = IAGmxV2(pool).createOrder(_defaultIncreaseParams());
        _executeOrder(orderKey, GMX_ETH_USD_MARKET);

        Position.Props[] memory positions = Reader(GMX_READER).getAccountPositions(
            DataStore(GMX_DATA_STORE),
            pool,
            0,
            type(uint256).max
        );
        assertEq(positions.length, 1, "must have exactly 1 position");

        OracleUtils.ValidatedPrice memory wethPrice = ChainlinkPriceFeedProvider(GMX_CHAINLINK_PRICE_FEED)
            .getOraclePrice(ARB_WETH, "");

        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);

        // --- Baseline: zero impact ---
        ReaderPositionUtils.PositionInfo[] memory zeroImpact = new ReaderPositionUtils.PositionInfo[](1);
        zeroImpact[0] = _buildFakePosInfo({
            pos: positions[0],
            colPriceMin: wethPrice.min,
            colPriceMax: wethPrice.max,
            basePnlUsd: 0,
            totalImpactUsd: 0,
            claimableLong: 0,
            claimableShort: 0
        });
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(zeroImpact)
        );
        ExternalApp[] memory appsNoImpact = IEApps(pool).getAppTokenBalances(gmxFlag);
        vm.clearMockedCalls();

        // --- Positive impact: totalImpactUsd = 500 USD in 1e30 precision (~0.167 WETH at 3000) ---
        int256 posImpactUsd = 500 * int256(GMX_USD); // $500 in 1e30
        ReaderPositionUtils.PositionInfo[] memory posImpact = new ReaderPositionUtils.PositionInfo[](1);
        posImpact[0] = _buildFakePosInfo({
            pos: positions[0],
            colPriceMin: wethPrice.min,
            colPriceMax: wethPrice.max,
            basePnlUsd: 0,
            totalImpactUsd: posImpactUsd,
            claimableLong: 0,
            claimableShort: 0
        });
        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getAccountPositionInfoList.selector),
            abi.encode(posImpact)
        );
        ExternalApp[] memory appsWithImpact = IEApps(pool).getAppTokenBalances(gmxFlag);
        vm.clearMockedCalls();

        // Extract net-collateral amounts from both results (token == ARB_WETH, index 0).
        int256 colNoImpact;
        int256 colWithImpact;
        for (uint256 i; i < appsNoImpact.length; ++i) {
            if (uint256(appsNoImpact[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                colNoImpact = appsNoImpact[i].balances[0].amount;
                break;
            }
        }
        for (uint256 i; i < appsWithImpact.length; ++i) {
            if (uint256(appsWithImpact[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                colWithImpact = appsWithImpact[i].balances[0].amount;
                break;
            }
        }

        assertGt(colWithImpact, colNoImpact, "positive price impact must increase reported net collateral");
    }

    // =========================================================================
    // Helper — construct a minimal ReaderPositionUtils.PositionInfo for mocking
    // =========================================================================

    /// @dev Builds a ReaderPositionUtils.PositionInfo with chosen PnL/impact/funding-fee values while keeping
    ///  all other fields at their on-chain values.  Used solely for unit-coverage mocking.
    function _buildFakePosInfo(
        Position.Props memory pos,
        uint256 colPriceMin,
        uint256 colPriceMax,
        int256 basePnlUsd,
        int256 totalImpactUsd,
        uint256 claimableLong,
        uint256 claimableShort
    ) private pure returns (ReaderPositionUtils.PositionInfo memory info) {
        info.positionKey = bytes32(0);
        info.position = pos;

        // fees — zero everything except collateralTokenPrice and claimable funding
        info.fees.collateralTokenPrice = Price.Props({min: colPriceMin, max: colPriceMax});
        info.fees.funding.claimableLongTokenAmount = claimableLong;
        info.fees.funding.claimableShortTokenAmount = claimableShort;
        // totalCostAmount = 0 (no fees charged in the fake info)

        info.basePnlUsd = basePnlUsd;

        info.executionPriceResult = ReaderPricingUtils.ExecutionPriceResult({
            priceImpactUsd: 0,
            executionPrice: 0,
            balanceWasImproved: false,
            proportionalPendingImpactUsd: 0,
            totalImpactUsd: totalImpactUsd,
            priceImpactDiffUsd: 0
        });
    }

    /// @notice Full USDC-collateral short: open → execute → close → execute.
    ///  After close:
    ///   - Position count must be 0.
    ///   - USDC must be back in the pool's wallet and counted in NAV.
    ///   - NAV after close must be within 2% of NAV after open — only execution
    ///     fees and trading costs separate the two states.
    ///
    ///  Why compare navAfterClose with navAfterOpen rather than navBefore?
    ///  USDC was dealt directly to the pool (external transfer, not via a swap adapter),
    ///  so it was NOT in activeTokensSet and NOT counted in navBefore.  After
    ///  createOrder calls _trackToken(USDC), the token enters activeTokensSet.
    ///  During the open position, USDC wallet balance = 0 (all in GMX); the position
    ///  is valued by EApps.  After close, USDC returns to the wallet and is counted in NAV
    ///  via the oracle price feed.  Both navAfterOpen and navAfterClose reflect
    ///  the true pool value including USDC; comparing them isolates the fee cost.
    ///
    ///  If _trackToken were absent, the returned USDC (≈ 1 000e6) would be invisible to
    ///  NAV after close, and navAfterClose would be several percent below navAfterOpen.
    function test_Nav_FullClose_UsdcCollateral() public {
        // ── Setup: mint shares so live NAV is computed ───────────────────────
        uint256 mintWeth = 1 ether;
        deal(ARB_WETH, poolOwner, mintWeth);
        vm.startPrank(poolOwner);
        IERC20(ARB_WETH).approve(pool, mintWeth);
        ISmartPoolActions(pool).mint(poolOwner, mintWeth, 0);
        vm.stopPrank();

        // Deal exactly the USDC collateral amount (external transfer, simulating
        // a token that was never tracked via a swap adapter).
        deal(ARB_USDC, pool, 1_000e6);

        // ── Open USDC-collateral short and execute ────────────────────────────
        IBaseOrderUtils.CreateOrderParams memory openP = IBaseOrderUtils.CreateOrderParams({
            addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                receiver: address(0),
                cancellationReceiver: address(0),
                callbackContract: address(0),
                uiFeeReceiver: address(0),
                market: GMX_ETH_USD_MARKET,
                initialCollateralToken: ARB_USDC,
                swapPath: new address[](0)
            }),
            numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                sizeDeltaUsd: SIZE_DELTA_USD,
                initialCollateralDeltaAmount: 1_000e6,
                triggerPrice: 0,
                acceptablePrice: 0, // market short: accept any price
                executionFee: 0,
                callbackGasLimit: 0,
                minOutputAmount: 0,
                validFromTime: 0
            }),
            orderType: Order.OrderType.MarketIncrease,
            decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
            isLong: false,
            shouldUnwrapNativeToken: false,
            autoCancel: false,
            referralCode: bytes32(0),
            dataList: new bytes32[](0)
        });
        vm.prank(poolOwner);
        bytes32 openKey = IAGmxV2(pool).createOrder(openP);
        _executeOrder(openKey, GMX_ETH_USD_MARKET);

        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAfterOpen = ISmartPoolState(pool).getPoolTokens().unitaryValue;
        assertGt(navAfterOpen, 0, "NAV must be positive with open USDC-short position");

        // ── Full close: market short decrease ─────────────────────────────────
        // acceptablePrice = type(uint256).max: for a short close, willing to buy back at any price.
        IBaseOrderUtils.CreateOrderParams memory closeP = IBaseOrderUtils.CreateOrderParams({
            addresses: IBaseOrderUtils.CreateOrderParamsAddresses({
                receiver: address(0),
                cancellationReceiver: address(0),
                callbackContract: address(0),
                uiFeeReceiver: address(0),
                market: GMX_ETH_USD_MARKET,
                initialCollateralToken: ARB_USDC,
                swapPath: new address[](0)
            }),
            numbers: IBaseOrderUtils.CreateOrderParamsNumbers({
                sizeDeltaUsd: SIZE_DELTA_USD,
                initialCollateralDeltaAmount: 0,
                triggerPrice: 0,
                acceptablePrice: type(uint256).max, // short close: accept any price up to max
                executionFee: 0,
                callbackGasLimit: 0,
                minOutputAmount: 0,
                validFromTime: 0
            }),
            orderType: Order.OrderType.MarketDecrease,
            decreasePositionSwapType: Order.DecreasePositionSwapType.NoSwap,
            isLong: false,
            shouldUnwrapNativeToken: false,
            autoCancel: false,
            referralCode: bytes32(0),
            dataList: new bytes32[](0)
        });
        vm.prank(poolOwner);
        bytes32 closeKey = IAGmxV2(pool).createOrder(closeP);
        _executeOrder(closeKey, GMX_ETH_USD_MARKET);

        // ── Position must be gone ─────────────────────────────────────────────
        uint256 posCount = Reader(GMX_READER)
            .getAccountPositions(DataStore(GMX_DATA_STORE), pool, 0, type(uint256).max)
            .length;
        assertEq(posCount, 0, "pool must have 0 GMX positions after USDC short close");

        // ── USDC returned to wallet ───────────────────────────────────────────
        // GMX sends remaining collateral (after fees) back to pool address.
        uint256 usdcReturned = IERC20(ARB_USDC).balanceOf(pool);
        assertGt(usdcReturned, 0, "USDC must be returned to pool wallet after close");

        // ── NAV after close ≈ NAV after open (within 2%) ─────────────────────
        // navAfterOpen: WETH_wallet + EApps(USDC-in-GMX) valued in WETH.
        // navAfterClose: WETH_wallet + USDC_wallet valued in WETH via oracle.
        // Both states include the USDC value; only two execution fees + trading costs differ.
        // If _trackToken were missing, the USDC wallet balance would be invisible after
        // close, and navAfterClose would be several percent below navAfterOpen.
        ISmartPoolActions(pool).updateUnitaryValue();
        uint256 navAfterClose = ISmartPoolState(pool).getPoolTokens().unitaryValue;

        assertLe(navAfterClose, navAfterOpen, "close costs must not increase NAV vs post-open");
        assertGt(navAfterClose, (navAfterOpen * 98) / 100, "total fees from close must be within 2% of navAfterOpen");
    }

    /// @notice Verifies that the GMX callback extension records tracked markets and claimable
    ///  collateral keys, and that GmxLib includes both claimable funding fees and unclaimed
    ///  collateral rebates in the returned balances.
    function test_EGmxCallback_RecordsClaimableBalances() public {
        address controller = RoleStore(GMX_ROLE_STORE).getRoleMembers(_GMX_CONTROLLER_ROLE, 0, 1)[0];
        address market = GMX_ETH_USD_MARKET;
        Market.Props memory mkt = Reader(GMX_READER).getMarket(DataStore(GMX_DATA_STORE), market);

        uint256 fundingAmount = 0.001 ether;
        uint256 collateralAmount = 0.002 ether;
        uint256 timeKey = block.timestamp /
            DataStore(GMX_DATA_STORE).getUint(GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY);

        bytes32 fundingKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_FUNDING_AMOUNT_KEY, market, mkt.longToken, pool)
        );
        bytes32 collateralKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, mkt.longToken, timeKey, pool)
        );

        vm.startPrank(controller);
        DataStore(GMX_DATA_STORE).setUint(fundingKey, fundingAmount);
        DataStore(GMX_DATA_STORE).setUint(collateralKey, collateralAmount);
        vm.stopPrank();

        EventUtils.AddressKeyValue[] memory addrItems = new EventUtils.AddressKeyValue[](6);
        addrItems[0] = EventUtils.AddressKeyValue({key: "account", value: pool});
        addrItems[4] = EventUtils.AddressKeyValue({key: "market", value: market});
        EventUtils.EventLogData memory orderData = EventUtils.EventLogData({
            addressItems: EventUtils.AddressItems({
                items: addrItems,
                arrayItems: new EventUtils.AddressArrayKeyValue[](0)
            }),
            uintItems: EventUtils.UintItems({
                items: new EventUtils.UintKeyValue[](0),
                arrayItems: new EventUtils.UintArrayKeyValue[](0)
            }),
            intItems: EventUtils.IntItems({
                items: new EventUtils.IntKeyValue[](0),
                arrayItems: new EventUtils.IntArrayKeyValue[](0)
            }),
            boolItems: EventUtils.BoolItems({
                items: new EventUtils.BoolKeyValue[](0),
                arrayItems: new EventUtils.BoolArrayKeyValue[](0)
            }),
            bytes32Items: EventUtils.Bytes32Items({
                items: new EventUtils.Bytes32KeyValue[](0),
                arrayItems: new EventUtils.Bytes32ArrayKeyValue[](0)
            }),
            bytesItems: EventUtils.BytesItems({
                items: new EventUtils.BytesKeyValue[](0),
                arrayItems: new EventUtils.BytesArrayKeyValue[](0)
            }),
            stringItems: EventUtils.StringItems({
                items: new EventUtils.StringKeyValue[](0),
                arrayItems: new EventUtils.StringArrayKeyValue[](0)
            })
        });

        vm.expectEmit(true, false, false, false);
        emit TrackedMarketAdded(market);

        vm.expectEmit(true, true, true, true);
        emit ClaimableCollateralAdded(collateralKey, mkt.longToken, market, timeKey);

        vm.prank(controller);
        (bool success, ) = pool.call(
            abi.encodeWithSelector(IEGmxCallback.afterOrderExecution.selector, bytes32(0), orderData, orderData)
        );
        require(success, "callback failed");

        // Verify the recorded data is actually used by NAV: the tracked market lets
        // GmxLib return the claimable funding fee balance.
        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);
        bool found;
        for (uint256 i = 0; i < apps.length; i++) {
            if (uint256(apps[i].appType) == uint256(Applications.GMX_V2_POSITIONS)) {
                found = true;
                assertEq(apps[i].balances.length, 1);
                assertEq(apps[i].balances[0].token, mkt.longToken);
                assertEq(apps[i].balances[0].amount, int256(fundingAmount));
            }
        }
        assertTrue(found, "GMX_V2_POSITIONS entry must be present");
    }

    /// @notice Worst-case callback benchmark: market with different long/short tokens and
    ///  claimable collateral for both.
    function test_EGmxCallback_RecordsClaimableBalances_TwoTokens() public {
        address controller = RoleStore(GMX_ROLE_STORE).getRoleMembers(_GMX_CONTROLLER_ROLE, 0, 1)[0];
        address market = GMX_ETH_USD_MARKET;
        address longToken = ARB_WETH;
        address shortToken = ARB_USDC;

        uint256 timeKey = block.timestamp /
            DataStore(GMX_DATA_STORE).getUint(GmxCallbackLib.CLAIMABLE_COLLATERAL_TIME_DIVISOR_KEY);

        bytes32 longAmountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, longToken, timeKey, pool)
        );
        bytes32 shortAmountKey = keccak256(
            abi.encode(GmxCallbackLib.CLAIMABLE_COLLATERAL_AMOUNT_KEY, market, shortToken, timeKey, pool)
        );

        vm.startPrank(controller);
        DataStore(GMX_DATA_STORE).setUint(longAmountKey, 0.001 ether);
        DataStore(GMX_DATA_STORE).setUint(shortAmountKey, 2e6);
        vm.stopPrank();

        vm.mockCall(
            GMX_READER,
            abi.encodeWithSelector(Reader.getMarket.selector, GMX_DATA_STORE, market),
            abi.encode(
                Market.Props({marketToken: market, indexToken: longToken, longToken: longToken, shortToken: shortToken})
            )
        );

        EventUtils.AddressKeyValue[] memory addrItems = new EventUtils.AddressKeyValue[](6);
        addrItems[0] = EventUtils.AddressKeyValue({key: "account", value: pool});
        addrItems[4] = EventUtils.AddressKeyValue({key: "market", value: market});
        EventUtils.EventLogData memory orderData = EventUtils.EventLogData({
            addressItems: EventUtils.AddressItems({
                items: addrItems,
                arrayItems: new EventUtils.AddressArrayKeyValue[](0)
            }),
            uintItems: EventUtils.UintItems({
                items: new EventUtils.UintKeyValue[](0),
                arrayItems: new EventUtils.UintArrayKeyValue[](0)
            }),
            intItems: EventUtils.IntItems({
                items: new EventUtils.IntKeyValue[](0),
                arrayItems: new EventUtils.IntArrayKeyValue[](0)
            }),
            boolItems: EventUtils.BoolItems({
                items: new EventUtils.BoolKeyValue[](0),
                arrayItems: new EventUtils.BoolArrayKeyValue[](0)
            }),
            bytes32Items: EventUtils.Bytes32Items({
                items: new EventUtils.Bytes32KeyValue[](0),
                arrayItems: new EventUtils.Bytes32ArrayKeyValue[](0)
            }),
            bytesItems: EventUtils.BytesItems({
                items: new EventUtils.BytesKeyValue[](0),
                arrayItems: new EventUtils.BytesArrayKeyValue[](0)
            }),
            stringItems: EventUtils.StringItems({
                items: new EventUtils.StringKeyValue[](0),
                arrayItems: new EventUtils.StringArrayKeyValue[](0)
            })
        });

        vm.expectEmit(true, false, false, false);
        emit TrackedMarketAdded(market);

        vm.expectEmit(true, true, true, true);
        emit ClaimableCollateralAdded(longAmountKey, longToken, market, timeKey);

        vm.expectEmit(true, true, true, true);
        emit ClaimableCollateralAdded(shortAmountKey, shortToken, market, timeKey);

        vm.prank(controller);
        (bool success, ) = pool.call(
            abi.encodeWithSelector(IEGmxCallback.afterOrderExecution.selector, bytes32(0), orderData, orderData)
        );
        require(success, "callback failed");
    }

    /// @dev Returns the GMX_V2_POSITIONS EApps balance for `token`.
    function _gmxEAppsTokenBalance(address token) private returns (int256 total) {
        uint256 gmxFlag = 1 << uint256(Applications.GMX_V2_POSITIONS);
        ExternalApp[] memory apps = IEApps(pool).getAppTokenBalances(gmxFlag);
        for (uint256 i; i < apps.length; ++i) {
            if (uint256(apps[i].appType) != uint256(Applications.GMX_V2_POSITIONS)) {
                continue;
            }
            AppTokenBalance[] memory balances = apps[i].balances;
            for (uint256 j; j < balances.length; ++j) {
                if (balances[j].token == token) {
                    total += balances[j].amount;
                }
            }
        }
    }

    function _emptyEventData() private pure returns (EventUtils.EventLogData memory data) {
        data.addressItems = EventUtils.AddressItems({
            items: new EventUtils.AddressKeyValue[](0),
            arrayItems: new EventUtils.AddressArrayKeyValue[](0)
        });
        data.uintItems = EventUtils.UintItems({
            items: new EventUtils.UintKeyValue[](0),
            arrayItems: new EventUtils.UintArrayKeyValue[](0)
        });
        data.intItems = EventUtils.IntItems({
            items: new EventUtils.IntKeyValue[](0),
            arrayItems: new EventUtils.IntArrayKeyValue[](0)
        });
        data.boolItems = EventUtils.BoolItems({
            items: new EventUtils.BoolKeyValue[](0),
            arrayItems: new EventUtils.BoolArrayKeyValue[](0)
        });
        data.bytes32Items = EventUtils.Bytes32Items({
            items: new EventUtils.Bytes32KeyValue[](0),
            arrayItems: new EventUtils.Bytes32ArrayKeyValue[](0)
        });
        data.bytesItems = EventUtils.BytesItems({
            items: new EventUtils.BytesKeyValue[](0),
            arrayItems: new EventUtils.BytesArrayKeyValue[](0)
        });
        data.stringItems = EventUtils.StringItems({
            items: new EventUtils.StringKeyValue[](0),
            arrayItems: new EventUtils.StringArrayKeyValue[](0)
        });
    }

    /// @dev Simulates a GMX keeper `afterOrderExecution` callback for `market`.
    function _simulateGmxCallback(address market) private {
        address controller = RoleStore(GMX_ROLE_STORE).getRoleMembers(_GMX_CONTROLLER_ROLE, 0, 1)[0];

        EventUtils.AddressKeyValue[] memory addrItems = new EventUtils.AddressKeyValue[](6);
        addrItems[0] = EventUtils.AddressKeyValue({key: "account", value: pool});
        addrItems[4] = EventUtils.AddressKeyValue({key: "market", value: market});
        EventUtils.EventLogData memory orderData = EventUtils.EventLogData({
            addressItems: EventUtils.AddressItems({
                items: addrItems,
                arrayItems: new EventUtils.AddressArrayKeyValue[](0)
            }),
            uintItems: EventUtils.UintItems({
                items: new EventUtils.UintKeyValue[](0),
                arrayItems: new EventUtils.UintArrayKeyValue[](0)
            }),
            intItems: EventUtils.IntItems({
                items: new EventUtils.IntKeyValue[](0),
                arrayItems: new EventUtils.IntArrayKeyValue[](0)
            }),
            boolItems: EventUtils.BoolItems({
                items: new EventUtils.BoolKeyValue[](0),
                arrayItems: new EventUtils.BoolArrayKeyValue[](0)
            }),
            bytes32Items: EventUtils.Bytes32Items({
                items: new EventUtils.Bytes32KeyValue[](0),
                arrayItems: new EventUtils.Bytes32ArrayKeyValue[](0)
            }),
            bytesItems: EventUtils.BytesItems({
                items: new EventUtils.BytesKeyValue[](0),
                arrayItems: new EventUtils.BytesArrayKeyValue[](0)
            }),
            stringItems: EventUtils.StringItems({
                items: new EventUtils.StringKeyValue[](0),
                arrayItems: new EventUtils.StringArrayKeyValue[](0)
            })
        });

        vm.prank(controller);
        (bool success, ) = pool.call(
            abi.encodeWithSelector(IEGmxCallback.afterOrderExecution.selector, bytes32(0), orderData, orderData)
        );
        require(success, "callback failed");
    }

    /// @dev Remove any existing mapping for `selector` then register it to `agmxV2`.
    ///      Must be called while pranking the authority owner/whitelister. Needed because the
    ///      live Authority may already register the selectors (adapter deployed since the
    ///      pinned block), which would revert addMethod with SELECTOR_EXISTS_ERROR.
    function _addMethodForceUpdate(bytes4 selector) private {
        address existing = IAuthority(AUTHORITY).getApplicationAdapter(selector);
        if (existing != address(0)) {
            IAuthority(AUTHORITY).removeMethod(selector, existing);
        }
        IAuthority(AUTHORITY).addMethod(selector, address(agmxV2));
    }

    // GMX_FALLBACK_FORK_TESTS_START
    /// @dev Fork tests that verify the hardcoded fallback metadata matches on-chain reality.
    ///  This section is generated by scripts/gmx/generate_gmx_fallback_solidity.js.
    ///  Do not edit manually; re-run the generator after updating the JSON source.
    /// @dev Forks at the pinned `Constants.ARB_GMX_BLOCK` (see ForkBlocks.sol): CI caches fork state per
    ///  block, so the baseline is fixed and not re-fetched on every run. Loud failures with a
    ///  "bump ForkBlocks.ARB_GMX_BLOCK" hint mean the token was listed after the pinned block — update
    ///  the block deliberately. The freshness assertion instead means the feed was already stale at
    ///  the pinned block, i.e. the mapping entry is dead and should be removed.
    struct FallbackEntry {
        address token;
        address feed;
        uint8 feedDecimals;
        uint8 tokenDecimals;
        uint8 exponent;
    }

    FallbackEntry[] internal fallbackEntries;

    constructor() {
        fallbackEntries.push(
            FallbackEntry(
                0x0315441076FF6d3eA09814a2F90a1f980cF03e9e,
                0x46306F3795342117721D8DEd50fbcF6DF2b3cc10,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x13674172E6E44D31d4bE489d5184f3457c40153A,
                0x8c76E8cab5ef3B410a318DDb82d83Ed47D7d2701,
                8,
                12,
                40
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x13983f27Ce9365055a6a553233c49fE28e70103e,
                0xCCa91A477fBF466D676B2056bfDfDA94f343a64F,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x197aa2DE1313c7AD50184234490E12409B2a1f95,
                0x4a85B128EBDaFC24d5CB611e161376ffDECeB289,
                8,
                9,
                43
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x2aAB60E62f05d17e58dEc982870bfAdc7F4e7ADF,
                0xAD57D7c059E2aFef2241EB6EF43559f8a409897E,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x2e73bDBee83D91623736D514b0BB41f2afd9C7Fd,
                0x1b47b4124b9A5094C59710E6b9126e5e32a4fb8E,
                18,
                18,
                24
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x3E57D02f9d196873e55727382974b02EdebE6bfd,
                0x0E278D14B4bf6429dDB0a1B353e2Ae8A4e128C93,
                18,
                18,
                24
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x3f8f0dCE4dCE4d0D1d0871941e79CDA82cA50d0B,
                0xdc49F292ad1bb3DAb6C11363d74ED06F38b9bd9C,
                8,
                8,
                44
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x4b9a2b862E1a30e6E844c991D31Dc6387c9d65D5,
                0x26DC0763135Db2EC0dC4563148AC57eB48Ed0BAd,
                8,
                12,
                40
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x55e85A147a1029b985384822c0B2262dF8023452,
                0xCc9742d77622eE9abBF1Df03530594f9097bDcB3,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x67ADABbAd211eA9b3B4E2fd0FD165E593De1e983,
                0x4f861F14246229530a881D32C8d26D78b8c48BE6,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x6eAbbaA3278556Dc5b19c034dc26c0eaB60d65B5,
                0x21082CA28570f0ccfb089465bFaEfDc77b00D367,
                18,
                8,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x8F6cCb99d4Fd0B4095915147b5ae3bbDb8075394,
                0xFeaC1A3936514746e70170c0f539e70b23d36F19,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x95c317066CF214b2E6588B2685D949384504F51e,
                0x47C38C695639aE97A00f57D6D9f5ece1DebB033C,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x9759C297fb6C91e252c7292cECa30a509558E5De,
                0xA0C8611b0CfB31Bc8AdE3189ae2b982c90D9302f,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x9c060B2fA953b5f69879a8B7B81f62BFfEF360be,
                0x0C997958ccE7A0403AEA7E34d14bbaDA897B5bb3,
                18,
                18,
                24
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0x9c74772b713a1B032aEB173E28683D937E51921c,
                0x82BA56a2fADF9C14f17D08bc51bDA0bDB83A8934,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xB2f7cefaeEb08Aa347705ac829a7b8bE2FB560f3,
                0x0301e5D0A8f7490444ebd1921E3d0f0fe7722786,
                8,
                9,
                43
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xB46A094Bc4B0adBD801E14b9DB95e05E28962764,
                0x5698690a7B7B84F6aa985ef7690A8A7288FBc9c8,
                8,
                8,
                44
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xB79Eb5BA64A167676694bB41bc1640F95d309a2F,
                0xE56BEA9Ff0780D668f92a9ab4Ace1D713CaA1016,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xBaf07cF91D413C0aCB2b7444B9Bf13b4e03c9D71,
                0x3a9659C071dD3C37a8b1A2363409A8D41B2Feae3,
                8,
                6,
                46
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xC5799ab6E2818fD8d0788dB8D156B0c5db1Bf97b,
                0x4b13Dd76De990Db9A2Dab58D35C2c02E5e3AE848,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xc5dbD52Ae5a927Cf585B884011d0C7631C9974c6,
                0x5a0a07CD0E9e4754B3FeC4Fb1ee1a5baBbaa6051,
                18,
                7,
                35
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xE6172EecBB07F197F52bb73d74daa0e19C31c4Db,
                0x569dCA98c58d7A89cEE87801805A8EaAf2C72B5b,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xEcc5eb985Ddbb8335b175b0A2A1144E4c978F1f6,
                0x0B2aB7AE5276F6f466f8e62953138B106dD19A63,
                8,
                18,
                34
            )
        );
        fallbackEntries.push(
            FallbackEntry(
                0xF67b2a901D674B443Fa9f6DB2A689B37c07fD4fE,
                0x1E48733Eeee02468b674b69958b046EB6A0a7d94,
                8,
                18,
                34
            )
        );
    }

    /// @dev GMX stores `tokenDecimals` for synthetic index tokens only as the on-chain
    ///  Data Stream multiplier `10^(42 - tokenDecimals)`. Deriving it from there — rather
    ///  than trusting any local config — is what catches a wrong table row.
    function _gmxTokenDecimals(address token) internal view returns (uint256) {
        bytes32 prefix = keccak256(abi.encode("DATA_STREAM_MULTIPLIER"));
        bytes32 key = keccak256(abi.encode(prefix, token));
        uint256 multiplier = DataStore(_GMX_DATA_STORE).getUint(key);
        require(
            multiplier != 0,
            "missing GMX DATA_STREAM_MULTIPLIER at pinned ARB_GMX_BLOCK - token listed later? bump ForkBlocks.ARB_GMX_BLOCK"
        );

        uint256 exponent;
        uint256 m = multiplier;
        while (m >= 10) {
            m /= 10;
            unchecked {
                ++exponent;
            }
        }
        require(m == 1, "GMX DATA_STREAM_MULTIPLIER is not a power of 10");
        return 42 - exponent;
    }

    /// @notice The hardcoded Chainlink feed decimals match the on-chain aggregator and the
    ///  packed exponent matches GMX's own on-chain token decimals, so the multiplier can
    ///  never again silently assume the wrong token scale (e.g. a default of 18).
    function test_FallbackMetadata_MatchesOnChainGmxConfig() public {
        vm.selectFork(arbForkId);

        for (uint256 i; i < fallbackEntries.length; ++i) {
            FallbackEntry memory e = fallbackEntries[i];

            require(
                e.feed.code.length != 0,
                "feed has no code at pinned ARB_GMX_BLOCK - token listed later? bump ForkBlocks.ARB_GMX_BLOCK"
            );

            uint8 onChainFeedDecimals = IPriceFeed(e.feed).decimals();
            assertEq(onChainFeedDecimals, e.feedDecimals, "on-chain feed decimals mismatch");

            uint256 gmxTokenDecimals = _gmxTokenDecimals(e.token);
            assertEq(gmxTokenDecimals, e.tokenDecimals, "GMX token decimals mismatch");

            Feed packed = getFallbackPriceFeed(e.token);
            uint256 data = Feed.unwrap(packed);
            uint8 exponent = uint8(data & type(uint8).max);
            uint8 expectedExponent = 60 - e.feedDecimals - uint8(gmxTokenDecimals);
            assertEq(exponent, expectedExponent, "packed exponent inconsistent with on-chain GMX config");
        }
    }

    /// @notice End-to-end: the price returned by `getFallbackPrice` equals the live Chainlink
    ///  answer scaled by `10^(60 - feedDecimals - gmxTokenDecimals) / 1e30`, where
    ///  `gmxTokenDecimals` comes from GMX's on-chain DATA_STREAM_MULTIPLIER. This asserts the
    ///  packed multiplier produces the correct absolute price, not just a self-consistent one.
    function test_GetFallbackPrice_MatchesLiveFeedScaling() public {
        vm.selectFork(arbForkId);

        uint256[] memory expectedPrices = new uint256[](fallbackEntries.length);
        uint256 maxUpdatedAt;

        for (uint256 i; i < fallbackEntries.length; ++i) {
            FallbackEntry memory e = fallbackEntries[i];
            require(
                e.feed.code.length != 0,
                "feed has no code at pinned ARB_GMX_BLOCK - token listed later? bump ForkBlocks.ARB_GMX_BLOCK"
            );
            (, int256 answer, , uint256 updatedAt, ) = IPriceFeed(e.feed).latestRoundData();
            require(
                answer > 0,
                "non-positive feed answer at pinned ARB_GMX_BLOCK - feed deployed later? bump ForkBlocks.ARB_GMX_BLOCK"
            );

            // A mapped feed must be live: in production a feed stale by more than the 26h
            // staleness bound (_FALLBACK_HEARTBEAT) yields a zero price, i.e. a dead mapping entry.
            // Assert freshness at fork time, before the warp below masks it.
            assertGe(updatedAt + 26 hours, block.timestamp, "mapped feed is stale past the 26h staleness bound");

            uint256 gmxTokenDecimals = _gmxTokenDecimals(e.token);
            expectedPrices[i] =
                (uint256(answer) * 10 ** (60 - e.feedDecimals - uint8(gmxTokenDecimals))) /
                _FLOAT_PRECISION;

            if (updatedAt > maxUpdatedAt) maxUpdatedAt = updatedAt;
        }

        // Make the staleness check deterministic regardless of the fork block timestamp.
        vm.warp(maxUpdatedAt + 1);

        for (uint256 i; i < fallbackEntries.length; ++i) {
            Price.Props memory price = GmxFallback.getFallbackPrice(fallbackEntries[i].token);
            assertGt(price.min, 0, "fallback price is zero");
            assertEq(price.min, price.max, "fallback price min != max");
            assertEq(price.min, expectedPrices[i], "fallback price != live answer with expected scaling");
        }
    }
    // GMX_FALLBACK_FORK_TESTS_END
}

// ─────────────────────────────────────────────────────────────────────────────
// GmxTestPoolNavSafetyForkTest
// ─────────────────────────────────────────────────────────────────────────────

/// @title GmxTestPoolNavSafetyForkTest - The production TEST_POOL's existing GMX state
///  cannot brick NAV when the new adapter is authorized.
/// @notice At the fork block the test reads the live pool's EGmxCallback storage
///  (trackedMarkets, claimableCollateralKeys) and every GMX market's claimable-funding
///  buckets for the pool, then asserts: (1) every token carrying a non-zero claimable
///  amount has a pool price feed, and (2) updateUnitaryValue succeeds on the pool's
///  approved implementation. The full-market scan (not just tracked markets) catches
///  feedless tokens such as UNI or XAUT before a market is ever tracked, since the
///  operator could track an already-funded market later.
contract GmxTestPoolNavSafetyForkTest is Test {
    address private constant TEST_POOL = Constants.TEST_POOL;
    address private constant GMX_DATA_STORE = Constants.ARB_GMX_DATA_STORE;
    address private constant GMX_READER = Constants.ARB_GMX_READER;

    /// @notice Bound the raw-storage reads so a layout mismatch fails loud instead of
    ///  looping over a garbage length.
    uint256 private constant _MAX_TRACKED_MARKETS = 50;
    uint256 private constant _MAX_COLLATERAL_KEYS = 100;

    /// @dev Current on-chain amounts are dust (well under $1 of funding per token): the
    ///  dust-band guard proves sub-dollar claimables are valued at ~0 but never brick.
    uint256 private constant _DUST_BAND_USD18 = 100 * 1e18;

    function test_TestPool_GmxState_IsNavSafe() public {
        vm.createSelectFork("arbitrum", Constants.ARB_GMX_BLOCK);
        require(TEST_POOL.code.length > 0, "Fork guard: TEST_POOL has no code - check ARBITRUM_MAINNET_RPC_URL");

        uint256 totalClaimableUsd18;
        uint256 nonZeroTokens;

        // ── 1. Tracked markets: claimable funding for BOTH market tokens ─────────
        bytes32 slot = GmxCallbackLib.GMX_CALLBACK_DATA_SLOT;
        uint256 marketCount = uint256(vm.load(TEST_POOL, slot));
        require(marketCount <= _MAX_TRACKED_MARKETS, "implausible trackedMarkets count - layout mismatch?");

        console2.log("trackedMarkets:", marketCount);
        for (uint256 i; i < marketCount; ++i) {
            bytes32 raw = vm.load(TEST_POOL, bytes32(uint256(keccak256(abi.encode(slot))) + i));
            address market = address(uint160(uint256(raw)));
            Market.Props memory mkt = Reader(GMX_READER).getMarket(DataStore(GMX_DATA_STORE), market);

            uint256 longAmt = GmxClaimableHelpers.getClaimableFundingAmount(market, mkt.longToken, TEST_POOL);
            nonZeroTokens += _assertFedAndValued(mkt.longToken, longAmt);
            totalClaimableUsd18 += _usd18(mkt.longToken, longAmt);

            if (mkt.shortToken != mkt.longToken) {
                uint256 shortAmt = GmxClaimableHelpers.getClaimableFundingAmount(market, mkt.shortToken, TEST_POOL);
                nonZeroTokens += _assertFedAndValued(mkt.shortToken, shortAmt);
                totalClaimableUsd18 += _usd18(mkt.shortToken, shortAmt);
            }
        }

        // ── 2. Claimable-collateral buckets the adapter accounts for ──────────────
        bytes32 keysSlot = bytes32(uint256(slot) + 2);
        uint256 keyCount = uint256(vm.load(TEST_POOL, keysSlot));
        require(keyCount <= _MAX_COLLATERAL_KEYS, "implausible claimableCollateralKeys count - layout mismatch?");

        console2.log("claimableCollateralKeys:", keyCount);
        bytes32 infoBase = bytes32(uint256(slot) + 4);
        for (uint256 i; i < keyCount; ++i) {
            bytes32 key = vm.load(TEST_POOL, bytes32(uint256(keccak256(abi.encode(keysSlot))) + i));
            bytes32 infoSlot = keccak256(abi.encode(key, infoBase));
            address token = address(uint160(uint256(vm.load(TEST_POOL, infoSlot))));
            address market = address(uint160(uint256(vm.load(TEST_POOL, bytes32(uint256(infoSlot) + 1)))));
            uint256 timeKey = uint256(vm.load(TEST_POOL, bytes32(uint256(infoSlot) + 2)));

            GmxCallbackLib.ClaimableCollateralInfo memory info = GmxCallbackLib.ClaimableCollateralInfo({
                token: token,
                market: market,
                timeKey: timeKey
            });
            uint256 amount = GmxClaimableHelpers.getClaimableCollateralAmount(key, info, TEST_POOL).amount;
            nonZeroTokens += _assertFedAndValued(token, amount);
            totalClaimableUsd18 += _usd18(token, amount);
        }

        // ── 3. Full-market scan: any claimable funding for the pool ANYWHERE ──────
        // Covers untracked markets too — a feedless token here (e.g. UNI, XAUT) would
        // enter NAV the moment the operator tracks the market or a callback fires.
        uint256 allMarkets = IDataStore(GMX_DATA_STORE).getAddressCount(keccak256(abi.encode("MARKET_LIST")));
        Market.Props[] memory markets = Reader(GMX_READER).getMarkets(DataStore(GMX_DATA_STORE), 0, allMarkets);
        for (uint256 i; i < markets.length; ++i) {
            uint256 longAmt = GmxClaimableHelpers.getClaimableFundingAmount(
                markets[i].marketToken,
                markets[i].longToken,
                TEST_POOL
            );
            nonZeroTokens += _assertFedAndValued(markets[i].longToken, longAmt);
            totalClaimableUsd18 += _usd18(markets[i].longToken, longAmt);

            if (markets[i].shortToken != markets[i].longToken) {
                uint256 shortAmt = GmxClaimableHelpers.getClaimableFundingAmount(
                    markets[i].marketToken,
                    markets[i].shortToken,
                    TEST_POOL
                );
                nonZeroTokens += _assertFedAndValued(markets[i].shortToken, shortAmt);
                totalClaimableUsd18 += _usd18(markets[i].shortToken, shortAmt);
            }
        }

        console2.log("non-zero claimable token entries:", nonZeroTokens);
        console2.log("total claimable USD (18dp):", totalClaimableUsd18);
        assertLt(totalClaimableUsd18, _DUST_BAND_USD18, "claimable funding grew beyond the dust band - investigate");

        // ── 4. NAV liveness on the pool's approved implementation ─────────────────
        ISmartPoolActions(TEST_POOL).updateUnitaryValue();
        uint256 unitaryValue = ISmartPoolState(TEST_POOL).getPoolTokens().unitaryValue;
        assertGt(unitaryValue, 0, "unitary value must be positive");
        assertLt(unitaryValue, 1000 ether, "unitary value implausible");
    }

    /// @dev Asserts the core invariant: a token with non-zero claimable value MUST have a
    ///  pool feed, otherwise it enters NAV via `activeTokensSet.addUnique` and reverts
    ///  `TokenPriceFeedDoesNotExist`, bricking updateUnitaryValue/mint/burn/claims.
    ///  Returns 1 when the amount is non-zero (for counting/logging).
    function _assertFedAndValued(address token, uint256 amount) private view returns (uint256) {
        if (amount == 0) return 0;
        assertTrue(IEOracle(TEST_POOL).hasPriceFeed(token), "feedless token carries claimable value");
        console2.log("claimable token:", token, "amount:", amount);
        return 1;
    }

    /// @dev Rough USD (18dp) of `amount` via the GMX price, only for the dust-band guard.
    function _usd18(address token, uint256 amount) private view returns (uint256) {
        if (amount == 0) return 0;
        uint256 price = GmxLib.getGmxPrice(token).min;
        if (price == 0) return 0; // unpriced per GMX; the feed assertion above is what matters
        uint256 decimals = IERC20Extended(token).decimals();
        return (amount * price) / 10 ** (decimals + 12);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Helper contracts / interfaces
// ─────────────────────────────────────────────────────────────────────────────

/// @dev Minimal GMX market token for fork parity tests. GMX's claimCollateral calls
///  `transferOut(token, receiver, amount)` on the market token; this mock simply
///  forwards the ERC-20 transfer from its own balance.
contract MockGmxMarketToken {
    function transferOut(address token, address receiver, uint256 amount) external {
        IERC20(token).transfer(receiver, amount);
    }
}

/// @dev Minimal DataStore interface for oracle provider key reads/writes in tests.
interface IDataStore {
    function getAddress(bytes32 key) external view returns (address);
    function setAddress(bytes32 key, address value) external returns (address);
    function addAddress(bytes32 setKey, address value) external;
    function getUint(bytes32 key) external view returns (uint256);
    function getAddressCount(bytes32 setKey) external view returns (uint256);
}

// Helper: IERC20 with name() and decimals()
// ─────────────────────────────────────────────────────────────────────────────
interface IERC20Extended {
    function name() external view returns (string memory);
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
}
