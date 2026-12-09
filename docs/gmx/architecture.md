# GMX v2 Adapter — Architecture

## Design Constraints

`AGmxV2` is a **stateless adapter** executed via `delegatecall` from the pool proxy. This means:

- **No storage variables** — all state lives in the pool's storage via `StorageLib`
- **Immutable constructor params** — chain-specific addresses stored as `immutable` to avoid storage
- **`onlyDelegateCall` modifier** — reverts if called directly (not via delegatecall)
- **Pool is the token vault** — collateral is held in the pool until an order is submitted

```solidity
// All canonical addresses are constants in GmxConstants (no constructor params needed):
IGmxExchangeRouter internal constant GMX_ROUTER = IGmxExchangeRouter(0x1C3fa76...);  // in GmxConstants.sol
address internal constant WRAPPED_NATIVE = 0x82aF49...;                              // WETH on Arbitrum
address internal constant _GMX_READER = 0x470fbC...;
address internal constant _GMX_DATA_STORE = 0xFD70de...;
uint256 internal constant ARBITRUM_CHAIN_ID = 42161;

// Delegatecall guard (the only immutable in AGmxV2):
address private immutable _adapter;  // = address(this) at deploy time
```

## Order Flow

### Create Increase Order

```
1. Pool owner calls createOrder(params)
2. Adapter validates:
   - `MixinFallback` routes call via `delegatecall` only if `msg.sender == pool().owner`; non-owners are `staticcall`ed
   - position count < 32 (`error MaxGmxPositionsReached()` in `GmxAdapterLib`)
   - computedFee <= 0.05 ETH (ExecutionFeeExceedsMax)
   - the non-directional market token ("funding token") has a pool BackGeoOracle feed (`TokenPriceFeedDoesNotExist`); the directional PnL token's feed is enforced later by `_trackToken`
   - the market's `indexToken` is priced by the GMX provider or by the hardcoded fallback list (UnpricedIndexToken)
3. Transfer collateral to GMX OrderVault:
   - if collateral == WETH: transfer (initialCollateral + executionFee) WETH
   - if collateral != WETH: transfer collateral + transfer executionFee WETH separately
4. Call ExchangeRouter.createOrder(params) → returns orderKey (bytes32)
5. GMX keeper executes at next oracle update → position opened in DataStore
```

### Supported Order Types

The adapter supports `MarketIncrease`, `MarketDecrease`, `LimitDecrease`, and `StopLossDecrease`.
Limit decreases already preserve `triggerPrice`, `validFromTime`, `autoCancel`, and callback settings,
and transfer only the execution fee, so they require no custom collateral-escrow handling.

`LimitIncrease` is a newer GMX order type and is **not currently supported** by the adapter. It may
be supported in the future with custom handling for its trigger price, validity window, and
auto-cancel behavior. There is no NAV limitation: pending limit-increase collateral and execution
fees are already accounted for by `GmxLib`, but the adapter must not erase those limit-specific
fields when constructing the order.

### Callback Design

Increase orders set `callbackContract = address(0)` and `callbackGasLimit = 0`: collateral, market,
and PnL tokens are already tracked at admission, and increases produce no price-impact rebate to
record. This avoids unnecessary execution-fee gas. The pool is nevertheless saved as GMX's callback
contract when that mapping has changed, so liquidation and ADL orders can call the pool later.
Decrease orders set the pool as callback because closes can produce claimable-collateral rebates
that must be recorded in pool storage.

Collateral is tracked at increase admission, valued by `GmxLib` while the order is pending, and then
valued either as an executed position or again as wallet funds after cancellation/refund. GMX invokes
`afterOrderExecution` inside `try/catch` and emits `AfterOrderExecutionError` instead of reverting the
order. A callback can therefore fail because of insufficient callback gas, malformed event data, or
an extension/Reader failure. In that case the extension never records the rebate key, so that rebate
is omitted from NAV until the operator reconstructs and claims it off-chain; merely pre-tracking the
market does not recover the missing key. This is an accepted Low-severity limitation also covered in
`security.md`.

`claimFundingFees` can remove a tracked market between creation and keeper execution because it only
checks executed positions and outstanding funding. A later execution callback adds the market back.
The fork tests cover pending-order NAV, execution/refund paths, repeat saved-callback writes,
market pruning/re-addition, and GMX's non-reverting callback-error behavior.

### Execution Fee Auto-Computation

The order entry points (`createOrder`, `updateOrder`) compute the execution fee on-chain via `GmxAdapterLib.computeExecutionFee`. No fee parameter is required from callers.

```
fee = adjustedGasLimit × tx.gasprice
adjustedGasLimit = baseGasLimit + 3×perOracleGas + applyFactor(orderGasLimit, multiplier)
```

All four inputs are read from the GMX DataStore at execution time (block-constant within a tx). This matches the formula in `GasUtils.adjustGasLimitForEstimate` and passes `validateExecutionFee` exactly.

**`updateOrder` tops up with the decrease-order gas limit plus the callback gas limit.** The adapter only creates updatable decrease-order types, so this covers their execution and rebate callback. Any excess beyond what the keeper needs is refunded by GMX to `cancellationReceiver` (the pool) after execution.

**Safety cap**: `executionFee <= _MAX_EXECUTION_FEE (0.05 ETH)` guards against extreme gas price spikes. At typical Arbitrum rates (<0.1 gwei), the real fee is ~0.0002 ETH.

**eth_call simulations**: `tx.gasprice = 0` in simulations means fee = 0 and WETH consumption is understated. Actual on-chain execution is always correct — the pool only needs sufficient combined ETH+WETH for the real fee.

### Cancel Order

GMX enforces a `REQUEST_EXPIRATION_TIME = 300 seconds` delay before a user can cancel an order. Attempting to cancel before this window results in `RequestNotYetCancellable`. This is a protocol-level constraint read from DataStore:

```
keccak256(abi.encode("REQUEST_EXPIRATION_TIME")) → 300 (seconds)
```

### Claim Collateral

`claimCollateral` reverts (arithmetic underflow panic in deployed contract) when nothing is claimable. Callers should only invoke this when they know collateral is available (e.g., after a failed order execution). Attempting to claim zero results in a revert from the ExchangeRouter.

### Update Order

Of the order types created by this adapter, only `LimitDecrease` and `StopLossDecrease` can be updated. Calling `updateOrder` on a `MarketIncrease` or `MarketDecrease` order results in:

```
OrderNotUpdatable(uint256 orderType)
```

This is a GMX protocol constraint, not an adapter limitation.

## Position Storage

GMX positions are **not ERC-20 tokens**. They are stored as structs in the GMX `DataStore` keyed by:

```
positionKey = keccak256(abi.encode(account, market, collateralToken, isLong))
```

Positions are retrieved via:

```solidity
IGmxReader(_reader).getAccountPositions(
    _dataStore,
    address(this),   // pool is the account
    0,
    _MAX_GMX_POSITIONS   // 32
)
```

`EnumerableValues.valuesAt(start, end)` in the deployed Reader **clamps `end` to the actual array length**, so requesting `end = 32` on an account with 2 positions safely returns 2 positions.

Note: `getAccountPositionCount` is an internal library function (`PositionStoreUtils`) and is **not exposed** by the deployed Reader contract. Always use `getAccountPositions(...).length` instead.

## Token Tracking

`_trackToken(initialCollateralToken)` is called at `createOrder` time. This registers the collateral token in the pool's active-tokens set so it is visible to NAV computation when the position is eventually settled (keeper sends collateral + PnL to the pool as ERC-20 tokens).

**Why `decreasePositionSwapType` is forced to `NoSwap`:**

GMX's `decreasePositionSwapType` controls implicit output swaps during position settlement:

| Value                           | Output token                                             |
| ------------------------------- | -------------------------------------------------------- |
| `NoSwap`                        | Collateral token (what was used to open)                 |
| `SwapPnlTokenToCollateralToken` | Collateral token (PnL index token swapped to collateral) |
| `SwapCollateralTokenToPnlToken` | **Market index token** (e.g. WETH on ETH/USD)            |

If `SwapCollateralTokenToPnlToken` were allowed, the settlement output would be the market's index/long token — a token we have no `_trackToken` record for — making it permanently invisible to NAV. The adapter forces `decreasePositionSwapType: NoSwap` so the output is always the collateral token already in the active-tokens set.

WETH (`GmxLib.WRAPPED_NATIVE`) is excluded from `_trackToken` because the pool's base token or oracle handles it separately.

## Position Limit

The adapter enforces a maximum of 32 concurrent GMX positions per pool (`_MAX_GMX_POSITIONS`). This is checked before every `createOrder`:

```solidity
function _assertPositionLimitNotReached() private view {
  require(
    _reader
      .getAccountPositions(_dataStore, address(this), 0, _MAX_GMX_POSITIONS)
      .length < _MAX_GMX_POSITIONS,
    MaxGmxPositionsReached()
  );
}
```

## Chain Guard

The adapter registers a `chainId = 42161` (Arbitrum One) guard. Any attempt to use the GMX adapter on a non-Arbitrum chain reverts with `NotArbitrum`:

```solidity
// GmxConstants exports the canonical value; AGmxV2 imports it instead of duplicating.
uint256 internal constant ARBITRUM_CHAIN_ID = 42161;  // in GmxConstants.sol

// AGmxV2 constructor — checked ONCE at deployment:
require(block.chainid == GmxConstants.ARBITRUM_CHAIN_ID, NotArbitrum());
```

The guard lives **only in the constructor**, not on individual entry points.
This is correct by design:

- The adapter is deployed as an immutable contract at a fixed address.
- The constructor check proves the adapter was deployed on Arbitrum.
- Individual entry points are protected by `onlyDelegateCall` (no direct calls)
  and by the pool's Authority routing (only registered on Arbitrum Authority).

The **real multi-chain boundary** is the app-activation gate in `EApps`/`GmxLib`:
because `GMX_V2_POSITIONS` is only set when `createOrder` runs (which
requires the adapter to be deployed and registered in Authority), pools on
non-Arbitrum chains never have this bit set and `GmxLib` is never invoked.

## Active Application Tracking

When a position is created, GMX is registered as an **active application** in the pool's app registry:

```solidity
// In AGmxV2.createOrder, after the order is submitted:
StorageLib.activeApplications().storeApplication(uint256(Applications.GMX_V2_POSITIONS));
```

This bit is checked by `EApps` before calling `GmxLib.getGmxPositionBalances`.
If the bit is not set, `GmxLib` is never called — no Arbitrum Reader RPC, no
Chainlink price lookups. This is the layer that makes GMX queries free for pools
that have never opened a GMX position.

## Token Tracking

Rigoblock's protocol rule: tokens are added to `activeTokensSet` when they
**enter** the pool (via `StorageLib.activeTokensSet().addUnique(...)`), not when
they leave.

**`createOrder` ALWAYS calls `_trackToken`** on the collateral token.
Although tokens are canonically tracked when they enter the pool, a token can sit
in the pool wallet without being in `activeTokensSet` if it arrived via a direct
external transfer rather than a swap adapter. GMX closes positions via keeper
execution, which sends collateral back to the pool wallet WITHOUT calling back
into the adapter. Open time is the only reliable hook — if we omit `_trackToken`
here, an externally-transferred collateral token stays invisible to wallet NAV
after position close.

For tokens that arrived via a swap adapter, `_trackToken` is a no-op (already
tracked). The call is always safe.

## Token Arrival Paths

Every token class involved in a GMX position has exactly one way value can
reach the pool wallet. Tracking and feed validation are organized around these
paths — see "Market Token Price-Feed Invariant" in `nav-accounting.md` for why
a feedless token in any of them is a hard revert, not a silent exclusion.

| Token class                         | Where the value sits pre-arrival                  | How it reaches the pool wallet                                                     | Adapter-gated?                    |
| ----------------------------------- | ------------------------------------------------- | ---------------------------------------------------------------------------------- | --------------------------------- |
| Collateral                          | Pool wallet → GMX OrderVault / DataStore position | Order execution (decrease/liquidation/ADL); `claimCollateral` for withheld rebates | Yes                               |
| PnL token (directional)             | Unrealized inside the GMX position                | Keeper-driven closes and liquidations send it to the pool wallet directly          | **No** — pre-tracked at admission |
| Native ETH                          | WETH collateral/PnL or unused WETH execution fee  | Liquidation/ADL unwraps and keeper execution-fee refunds                           | **No** — pre-tracked at admission |
| Funding tokens (both market tokens) | GMX DataStore `CLAIMABLE_FUNDING_AMOUNT` bucket   | Only via `claimFundingFees`, which calls `_trackToken` BEFORE transferring         | Yes (claim)                       |
| IndexToken                          | Never held                                        | Never transferred; priced by GMX's provider for position valuation only            | n/a                               |

**Ungated paths must be pre-tracked.** The PnL token can arrive WITHOUT any
adapter call (keeper-driven closes/liquidations), which is why `createOrder` tracks it at
admission. Every order also tracks `address(0)`: keeper-created liquidation/ADL orders can unwrap
WETH collateral or PnL, and any order can refund unused execution fees as native ETH regardless of
its collateral or PnL token. `updateOrder` repeats native activation when topping up the fee.
`EGmxCallback.afterOrderExecution` records claimable-collateral keys and markets, while `receive()`
only accepts native currency: neither activates native ETH in the pool's active-token set. In
addition, `GmxLib` appends a one-wei native-ETH balance whenever an open position or pending order
contributes balances, so `purgeInactiveTokensAndApps` cannot remove native ETH during GMX exposure.
Funding or claimable balances without a position/order, a WETH pool base token, and unrelated active
WETH wallet balances do not retain the sentinel; native ETH prunes naturally after all GMX exposure
ends. Native liquidation/ADL payouts and execution-fee refunds therefore remain visible to NAV.

**Pre-claim funding is valued independently of tracking.** Claimable funding
appears in NAV via the `GMX_V2_POSITIONS` app-balance read (`GmxLib`), which
does not depend on active-token membership; the feed requirement only bites at
claim time (`_trackToken`) and at NAV time once the token is in the wallet.

### Upgrade Protocol

GMX has shipped breaking changes without notice — the v2.2c and v2.2.1 router rotations
required adapter migrations (`assertRouterAuthorized` exists precisely because the ExchangeRouter
can lose the CONTROLLER role). A future GMX version
could introduce a NEW token-arrival path (e.g. auto-transferring funding to the
position holder on close). Any adapter change following a GMX upgrade MUST
re-verify every arrival path in the table above against the new GMX version,
and any ungated arrival path must be pre-tracked at admission like the PnL
token.

### External Positions and Griefing

A third party cannot open a GMX position "for" the pool, so the feed-brick
vector (a feedless token entering NAV) cannot be triggered externally — only by
the pool operator's own actions, which admission now feed-validates:

- **Attribution**: GMX's `ExchangeRouter.createOrder` sets `account = msg.sender`
  (`lib/gmx-synthetics/contracts/router/ExchangeRouter.sol:222`), and `OrderUtils`
  writes that account into the order (`order.setAccount(account)`,
  `lib/gmx-synthetics/contracts/order/OrderUtils.sol:239`) and keys the position
  by it (`OrderUtils.sol:321`). Positions, funding, and claimable collateral are
  only ever recorded in the DataStore under `account` — caller-supplied fields
  like `receiver` cannot re-attribute them.
- **Collateral**: the adapter pushes collateral to the OrderVault itself
  (`AGmxV2.sol:93-100`); there is no standing ERC-20 allowance from the pool to
  GMX. GMX measures collateral via `orderVault.recordTransferIn`
  (`OrderUtils.sol:122,186`), so tokens an attacker sends to the vault are
  credited to the attacker's own orders, never to the pool.
- **Callbacks**: `EGmxCallback.afterOrderExecution` is gated by
  `onlyGmxController` (`EGmxCallback.sol:32-35`) and further requires the
  event's `account == address(this)` (`EGmxCallback.sol:48`), so an attacker
  cannot forge a callback to inject a tracked market or collateral key.
- **Enumeration**: `GmxLib` reads positions, orders, and claimables strictly
  from DataStore state keyed by `address(this)` (the pool —
  `GmxLib.sol:35-38,62,174-212`). Nothing attacker-writable enters the NAV
  enumeration.
- **Benign cases**: tokens donated directly to the pool wallet but NOT in the
  active-tokens set are ignored by NAV — wallet balances are only counted for
  active-set tokens (`MixinPoolValue.sol:152-160`), so a dust donation neither
  counts nor reverts. Tokens sent to GMX's OrderVault without an order are
  unattributed and uncounted.

## Referral Code

All orders pass `referralCode: bytes32(0)` to GMX — no referral code is accepted or stored.

Accepting a referral code as a constructor parameter would allow the pool operator to register their own code and earn GMX token rebates from every pool trade (conflict of interest — rebate goes to the operator's EOA, not the pool). Hardcoding `bytes32(0)` eliminates this with no impact on trading functionality. See `docs/gmx/security.md` for full analysis.

## Common Pitfalls

These are GMX-specific pitfalls discovered during implementation.
General adapter pitfalls live in AGENTS.md.

1. **`ARBITRUM_CHAIN_ID` lives in `GmxConstants`** — `GmxConstants.ARBITRUM_CHAIN_ID` is the single canonical constant. `AGmxV2` imports it from `GmxConstants`. Never define a duplicate `_ARBITRUM_CHAIN_ID` in the adapter or elsewhere.

2. **No chain-ID guard in `GmxLib.getGmxPositionBalances`** — The real guard is the app-activation bit (`GMX_V2_POSITIONS`), set only via `AGmxV2.createOrder`, which is constructor-guarded to Arbitrum. A `block.chainid` check inside `GmxLib` is redundant and hides the real guard. Do not add one.

3. **Always call `_trackToken` on collateral in `createOrder`** — See Token Tracking section above. The call is idempotent for normal flows and essential for the external-transfer edge case.

4. **Realized P&L tests require mocking oracle BEFORE `_executeOrder`** — `_executeOrder` routes to Chainlink then calls the keeper. Mock the Chainlink price feed BEFORE calling `_executeOrder` so the keeper executes at the mocked price. `_executeOrder` calls `vm.clearMockedCalls()` at the end — cleanup is automatic. Mocking only for the `updateUnitaryValue` call after close validates NAV display, not that any profit was actually realized.

5. **Negative net position value is floored at zero** — `_computeGmxNetCollateral` may return a negative `int256` when estimated fees exceed deposited collateral. `_appendGmxPosBalances` drops these (`if (net > 0)`). This is correct: GMX v2 guarantees the pool can never owe more than its deposited collateral. A negative computed value means the position is in the liquidation queue; flooring at zero is a slight understatement (never an overstatement) of recovery. Never propagate the negative value.

6. **`GmxLib` returns native collateral tokens, not WETH** — Balances are `{token: collateralToken, amount: net}`. This makes purge protection implicit (USDC appears in `EApps` output → `purgeInactiveTokensAndApps` finds `inApp = true` → USDC not removed). See `docs/gmx/nav-accounting.md` for full explanation.
