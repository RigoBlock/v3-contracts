# GMX v2 NAV Accounting

> **Update (protocol v4.6.0, 2026-10-20): `ENavView` and the `NavView` library were removed from
> the codebase** (per-chain `EApps` split: `EAppsArbitrum` on 42161 now carries the GMX branch;
> see docs/lighter/INTEGRATION.md, "Per-chain EApps split and ENavView removal"). The sections
> below that reference `ENavView`/`NavView` are kept for historical context — on current code,
> `EAppsArbitrum.getAppTokenBalances` is the only NAV evaluation path.

## Overview

Open GMX perpetual positions must be included in the pool's Net Asset Value (NAV). Because positions are stored in the GMX DataStore (not as ERC-20 tokens), the standard token-based NAV calculation is insufficient. Rigoblock uses a dedicated **active-app gate** plus **Reader calls** to include GMX position value.

## Components

| Component             | Responsibility                                                                     |
| --------------------- | ---------------------------------------------------------------------------------- |
| `EAppsArbitrum`       | Per-call position valuation (called by delegates during deposits/withdrawals)      |
| `GmxLib`              | NAV-only position/order/callback balance assembly                                  |
| `GmxAdapterLib`       | Adapter-only helpers: execution fee, position limit, market queries                |
| `GmxFallback`         | Hardcoded Chainlink fallback feeds for synthetic GMX index tokens                  |
| `GmxClaimableHelpers` | Shared DataStore readers for claimable funding/collateral amounts                  |
| `GmxConstants`        | Shared canonical Arbitrum addresses and GMX DataStore key hashes                   |
| `gmx-synthetics`      | Pinned submodule: `Position.Props`, `PositionInfo`, `Market.Props`, `MarketPrices` |

## Position Valuation Flow

### 1. Active-App Gate

Before querying GMX, `EApps` checks whether the pool has any GMX activity via `ApplicationsLib`:

```solidity
// ApplicationsLib tracks which external apps are active for this pool.
// The GMX_V2_POSITIONS bit is set the first time createOrder is called
// (via StorageLib.activeApplications().storeApplication(GMX_V2_POSITIONS)).
// If the bit is not set, the pool has never had a GMX position and
// GmxLib.getGmxPositionBalances is never invoked — no RPC calls to Arbitrum Reader.
```

This gate is the **primary multi-chain safety boundary**: because `AGmxV2.createOrder`
guards its constructor with `GmxConstants.ARBITRUM_CHAIN_ID`, the `GMX_V2_POSITIONS` bit is
never set on non-Arbitrum deployments, so `GmxLib` is never called there.

`GmxLib.getGmxPositionBalances` itself intentionally has **no chain-ID guard**.
Adding one would be redundant and would obscure the real guard location (the adapter constructor).

### 2. Fetch Positions

```solidity
Position.Props[] memory positions = IGmxReader(_reader).getAccountPositions(
    _dataStore,
    poolAddress,
    0,
    32   // clamps safely to actual count
);
```

If `positions.length == 0`, valuation returns 0 without hitting `getAccountPositionInfoList`.

### 3. Fetch Markets

Each position references a `market` address. The `getAccountPositionInfoList` call requires `GmxMarketPrices` per market. Current prices are fetched from `GmxLib.getGmxPrice`:

```solidity
// GmxFallback uses the hardcoded Chainlink provider constant (Arbitrum One):
// address private constant _GMX_CHAINLINK_PRICE_FEED = 0x90218fbb...;
GmxValidatedPrice memory validated =
    IGmxChainlinkPriceFeedProvider(_GMX_CHAINLINK_PRICE_FEED).getOraclePrice(token, "");
Price.Props memory price = Price.Props({ min: validated.min, max: validated.max });
```

All canonical GMX addresses (`_GMX_READER`, `_GMX_DATA_STORE`, `_GMX_REFERRAL_STORAGE`,
`_GMX_CHAINLINK_PRICE_FEED`, `_WRAPPED_NATIVE`, `ARBITRUM_CHAIN_ID`) live in
`GmxConstants.sol` and are re-exported by `GmxLib.sol` for backward compatibility —
they are NOT threaded through constructor parameters.

### 4. Fallback Chainlink Feeds for Synthetic Index Tokens

Some GMX synthetic index tokens (e.g. LIT/USD, XMR/USD) are priced off-chain via
Data Streams and therefore have no on-chain `priceFeed` entry in the GMX
Chainlink provider. Rigoblock cannot read those signed Data Stream prices in its NAV path. If such
a token were left unpriced, any position using it as an index token would have its unrealised PnL
excluded from NAV.

`GmxFallback` keeps a hardcoded, batched list of fallback entries that
map each synthetic index token address to an on-chain Chainlink USD aggregator
and a multiplier:

```solidity
// multiplier = 10^60 / 10^feedDecimals / 10^tokenDecimals
uint256 scaledPrice = (answer * multiplier) / 1e30;
```

- `GmxAdapterLib.isIndexTokenPriced()` returns `true` for tokens priced by either the GMX
  provider or the fallback list.
- `AGmxV2.createOrder()` rejects markets whose `indexToken` is not priced,
  preventing new NAV blind spots.
- The fallback list lives in `GmxFallback.getFallbackPriceFeed()` and is maintained by the
  scripts in `scripts/gmx/`.

**Bug bounty scope note.** The fallback mapping is generated against a pinned fork block
(`Constants.ARB_GMX_BLOCK`), and the fork tests verify it against chain state at that block.
Changes to the mapping that result solely from bumping the pinned block — e.g. a Chainlink
fallback aggregator going stale, or GMX deprecating/delisting a synthetic token — are considered
informative maintenance, not vulnerabilities, and are out of scope of the bug bounty
program. A stale fallback aggregator is not necessarily a stale GMX Data Stream: GMX may continue
executing with fresh signed prices while Rigoblock rejects new orders and uses collateral-only NAV.
In-scope findings are wrong multipliers/feeds relative to on-chain GMX config at the pinned block,
or code defects in the pricing logic itself.

### 5. Get Position Info

```solidity
ReaderPositionUtils.PositionInfo[] memory infos = Reader(_GMX_READER).getAccountPositionInfoList(
    DataStore(_GMX_DATA_STORE),
    IReferralStorage(_GMX_REFERRAL_STORAGE),
    account,
    markets,          // address[] per-position market addresses
    marketPrices,     // MarketUtils.MarketPrices[] with min/max for index/long/short tokens
    address(0),       // no UI fee receiver
    0,
    type(uint256).max
);
```

Each `PositionInfo` contains:

- `position.numbers.collateralAmount` — deposited collateral
- `fees.funding.claimableLongTokenAmount` — accrued funding fees (long)
- `fees.funding.claimableShortTokenAmount` — accrued funding fees (short)
- `pnlAfterPriceImpact` — unrealised PnL in USD (18 decimals)

### 6. Funding Fee Inclusion

Claimable funding fees are returned as native market tokens — not converted to any common denomination:

```solidity
uint256 cl = posInfo.fees.funding.claimableLongTokenAmount;
if (cl > 0) tmp[count++] = AppTokenBalance({token: mkt.longToken, amount: int256(cl)});
uint256 cs = posInfo.fees.funding.claimableShortTokenAmount;
if (cs > 0) tmp[count++] = AppTokenBalance({token: mkt.shortToken, amount: int256(cs)});
```

NavView prices each token via `EOracle.convertTokenAmount` using the pool's standard Chainlink feeds.

The `claimableLongTokenAmount` / `claimableShortTokenAmount` values returned by the live Reader are **unflushed** accrued funding for the still-open position. After a decrease order executes, GMX moves the settled portion into the `CLAIMABLE_FUNDING_AMOUNT` DataStore bucket. `GmxLib._getClaimableBalances` reads the DataStore bucket, while `_getExecutedPositionBalances` reads the live Reader projection for any remaining open position. These two sources are non-overlapping for the same market/token: the flushed bucket represents historical funding that has already been removed from the live position projection. This is exercised by the real-fork test `test_ClaimFundingFees_PartialDecreaseFlushesFundingFees` in `test/extensions/AGmxV2Fork.t.sol`, which accrues funding over 30 days, performs a partial decrease, and verifies that claiming the DataStore amount reduces EApps by exactly the claimed value while the remaining position is still valued.

### 7. Aggregate Value — Native Token Design

`GmxLib` returns **native collateral tokens** in `AppTokenBalance[]`:

```solidity
address colToken = posInfo.position.addresses.collateralToken;
int256 net = _computeGmxNetCollateral(posInfo);
if (net > 0 || (cl == 0 && cs == 0)) {
    tmp[count++] = AppTokenBalance({token: colToken, amount: net > 0 ? net : int256(1)});
}
```

**Why native tokens?**

1. **Purge protection is implicit**: a USDC-collateral position returns `{token: USDC, amount: net}`. When `EApps` reports USDC with a positive amount, `purgeInactiveTokensAndApps` finds `inApp = true` for USDC and does not remove it from `activeTokensSet`. A WETH-conversion approach breaks this: USDC never appears in `EApps` output → wallet balance 0 during open position → USDC gets purged → returned collateral invisible to NAV.
2. **No double-conversion error**: NavView already converts each `AppTokenBalance` to the pool's base token via `EOracle.convertTokenAmount`. Converting to WETH first, then to base token, introduces an additional step with no benefit.
3. **Simplicity**: ~60 lines of conversion math eliminated.

`_WRAPPED_NATIVE` is only used by `_safeGetGmxPrice` (to build `GmxMarketPrices` for the Reader call) and is not present in the returned balances.

## Address Constants (Arbitrum One)

All canonical GMX addresses live in `GmxConstants.sol` (updated for the GMX v2.2.1
October 2026 deployment):

```solidity
uint256 internal constant ARBITRUM_CHAIN_ID          = 42161;
address internal constant _GMX_READER                = 0xAda708aFf0f1D784D28cd8Ff4d6D977fF9599e5D;
address internal constant _GMX_DATA_STORE            = 0xFD70de6b91282D8017aA4E741e9Ae325CAb992d8;
address internal constant _GMX_REFERRAL_STORAGE      = 0xe6fab3F0c7199b0d34d7FbE83394fc0e0D06e99d;
address internal constant _GMX_CHAINLINK_PRICE_FEED  = 0x90218fbb064b1475E4382b041Cc7ccF08AF718B0;
address internal constant WRAPPED_NATIVE             = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1; // WETH
```

`GmxLib` re-exports these constants so existing consumers keep working, but
new code should import `GmxConstants` directly.

`AGmxV2` and `EGmxCallback` import `GmxConstants` instead of `GmxLib` so the
adapter/callback surface does not pull NAV-only code into their bytecode.

`ENavView` constructor now takes **only 2 parameters**: `grgStakingProxy` and
`univ4Posm` — GMX addresses are embedded in `GmxConstants`, not threaded
through constructors. The old `GmxParams` struct in `NavView` has been removed.

## EApps vs ENavView

|                   | `EApps`                                     | `ENavView`               |
| ----------------- | ------------------------------------------- | ------------------------ |
| Called by         | Pool during mint/redeem                     | Off-chain via staticcall |
| Execution context | delegatecall from pool                      | delegatecall from pool   |
| Purpose           | Include GMX value in deposit/withdrawal NAV | Read-only NAV snapshot   |
| Gas sensitivity   | High (must be cheap for users)              | Low (view only)          |
| Chain guard       | none (activation gate is sufficient)        | none (same)              |
| Active-app gate   | ✅                                          | ✅                       |

## Zero-Position Fast Path

If the pool has no open GMX positions:

1. `activeApps & GMX_V2_POSITIONS == 0` → skip entirely (no RPC call)
2. OR positions array length == 0 → returns 0 without `getAccountPositionInfoList`

Both paths ensure GMX queries add negligible overhead to pools with no activity.

## Staleness Handling

GMX position data inherits Chainlink oracle staleness. The primary GMX provider enforces GMX's per-token `PRICE_FEED_HEARTBEAT_DURATION`; `GmxLib` adds no second freshness check on that path. Production usage should ensure Chainlink feeds are live.

`GmxLib.getGmxPrice` wraps the call in a `try/catch` — if the provider reverts (paused, missing, stale, or removed feed) it falls back to the hardcoded Chainlink aggregator, which instead uses Rigoblock's global 26-hour heartbeat. If the fallback is also unavailable/stale, it returns a zero `Price.Props`. The position retains its collateral-only balance, and all pool operations remain available. Thus primary-feed and fallback-feed failure triggers differ by configuration, but both converge on the same documented collateral-only behavior.

### Why the fallback heartbeat is 26 hours

`_FALLBACK_HEARTBEAT` must **strictly exceed** the largest heartbeat among the guarded feeds. 26 of the 27 fallback rows are crypto feeds that publish every few minutes, so the bound never binds for them. The 27th row is SPY/USD, whose only guaranteed publication is its own 24-hour heartbeat. Measured on Arbitrum, ordinary heartbeat-only SPY rounds have landed +6s, +13s and +25s past the 24h mark — with a 24h bound the staleness guard fires on the publication jitter of a perfectly healthy round, mispricing every GMX position in the pool for the duration. 26h absorbs the jitter with ~240x margin and also tolerates multi-hour Chainlink infrastructure delays. Residual semantics between 24h and 26h of a genuinely dead feed: the last answer is still returned and PnL is computed off the last price. Past the bound the price reads zero, which is handled as below.

### Zero-price semantics

A zero index-token price must never reach GMX's PnL math: GMX's `getPositionPnlUsd` does not guard against it and would fabricate a −100% (long) or +100% (short) PnL. `_computeGmxNetCollateral` therefore checks both the collateral price and the index-token price (`GmxLib.sol`). If either reads zero, PnL is unknowable—not zero—and the position retains its **collateral-only** balance. Mint, burn, purge, and NAV updates continue normally.

### Checks deliberately not performed

The following are intentionally omitted; please do not report them:

- **`updatedAt` in the future** (`updatedAt > block.timestamp`): would require a Chainlink aggregator stamping rounds with a future timestamp. That is a catastrophic feed failure, i.e. third-party oracle misbehaviour, which is out of scope of the bug bounty program. No gas is spent guarding it.
- **Per-feed heartbeat bounds**: the single 26h constant covers all rows; a per-feed bound packed into the `uint168` would add lookup cost for no security gain (see margin argument above).

> **NAV impact of fallback:** `_collateralOnlyBalances` ignores unrealised PnL, price impact, and fees. Collateral-only is not a lower bound or a universally conservative estimate: it can overstate a losing position or underestimate a profitable one for as long as an oracle or Reader outage persists. Zeroing collateral would create the opposite error and potential mint/burn dilution; blocking the pool would create a GMX-specific DoS for every holder. The protocol therefore accepts this bounded-information approximation and keeps mint, burn, purge, and NAV updates available. The app cannot be purged while an open position reports collateral or the dust sentinel. Changed v2.2.1 Reader ABI types are imported from the pinned `2026-10-23-deployments` submodule.

## Negative and Zero Net Position Value

`_computeGmxNetCollateral` returns `int256`. Negative or zero net values do not add an uncertain
liability; instead, the position reports one wei when it has no claimable funding entries. The
non-empty balance prevents `purgeInactiveTokensAndApps` from dropping the GMX app while the position
remains open, so recovery or liquidation proceeds remain visible. Ordinary unvested claimable
collateral (zero factor and zero reduction) contributes its remaining raw `amount - claimed` to NAV
during the delay, because GMX defaults such buckets to fully claimable after the delay if the factor
and reduction remain zero. Its immediately claimable amount is still zero during vesting. Factor- or
reduction-adjusted buckets keep the GMX claim-time math. The positive NAV amount prevents purging,
and premature claims cannot remove the storage key. GMX does not decrement the account's raw rebate
key on claims, so a partial-factor claim can leave `claimed < amount` with nothing left to claim;
such fully claimed keys are removed.

**Late-reduction risk.** GMX's config keeper can set a reduction factor at any time, including during
the delay. The remaining raw value is therefore an optimistic valuation while the factor and
reduction remain zero. If a reduction arrives, the next NAV computation immediately replaces the raw amount with the
current factor/reduction-adjusted amount. No arbitrary haircut is applied: it would substitute a
different valuation error, while returning to zero would restore the original mint/dilution window.
Operators should monitor GMX's factor and reduction configuration events for tracked rebates.

**Time-divisor changes.** If GMX increases `CLAIMABLE_COLLATERAL_TIME_DIVISOR` after a key is
recorded, the recomputed maturity can move into the future. The saturated `timeDiff = 0` branch then
keeps the remaining raw value in NAV beyond the original vesting schedule while the immediately
claimable amount remains zero. This is the same external-configuration timing risk as a late
reduction, extended over a potentially longer window; operators should monitor divisor changes too.

A separate one-wei native-ETH entry is appended whenever an open position or pending order
contributes balances. This covers keeper-created liquidation/ADL unwraps and unused execution-fee
refunds, both of which can arrive as native ETH regardless of the collateral or PnL token. Funding
or claimable balances without a position/order, a WETH pool base token, and unrelated active WETH
wallet balances do not retain the sentinel; native ETH can be pruned after all GMX exposure ends.

## Collateral Token Tracking Design

**Normal flow:**

1. Pool owner swaps ETH → USDC via `AUniswap` / `A0xRouter`
2. The swap adapter calls `_trackToken(USDC)` on token arrival → USDC enters `activeTokensSet`
3. Pool owner calls `createOrder` with USDC collateral
4. `createOrder` calls `_trackToken(params.initialCollateralToken)` — no-op if already tracked; ensures tracking if token arrived via direct transfer (bypassing swap adapters)
5. USDC leaves pool wallet → GMX OrderVault → position opened in DataStore
6. **While open**: `GmxLib` returns `{token: USDC, amount: net}` via `EApps` → USDC found `inApp` → purge protection active → NAV correct
7. Pool owner calls `createOrder` → position executed → USDC returns to pool wallet
8. USDC is in `activeTokensSet` → wallet balance counted in NAV ✓

**Why `createOrder` ALWAYS calls `_trackToken`:**

GMX closes positions via keeper execution, which sends collateral back to the pool wallet WITHOUT calling back into the adapter. Open time is the only reliable hook to ensure the collateral token is tracked. If the token arrived via a swap adapter it is already tracked (`_trackToken` is a no-op); if it arrived via direct external transfer, `_trackToken` adds it at open time so the returned collateral is visible after close.

## Market Token Price-Feed Invariant

**Invariant:** any token that can appear as a non-zero balance in NAV MUST have a pool BackGeoOracle price feed.

A feedless token in a NAV path is not skipped — it reverts with `TokenPriceFeedDoesNotExist` at `activeTokensSet.addUnique` time. That reverts `updateUnitaryValue`, mint, burn, and `claimFundingFees` (the claim path itself needs the feed via `_trackToken`). GMX claimable funding never expires, so the freeze is indefinite: it only ends when a feed is registered for the token (a permissionless action) or the adapter is upgraded.

**Why both market tokens are in scope:** GMX pays funding in BOTH market tokens of a position (longToken and shortToken), regardless of direction, and `GmxLib` queries `CLAIMABLE_FUNDING_AMOUNT` for both (see `EGmxCallback.trackedMarkets` above). The pre-fix adapter validated only the collateral token and the directional PnL token at admission, so a short on a market whose non-directional token had no feed (e.g. UNI/USD, with UNI feedless and USDC fed) was admitted; accrued UNI-denominated funding later entered NAV and froze the pool. Lesson: the feed requirement applies to every token that can carry value — not just tokens the position "holds".

**Admission behavior after the fix** (`AGmxV2.createOrder`):

| Token                                          | Requirement                                                                                          | Tracked at admission?                                                                                                                      |
| ---------------------------------------------- | ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| Collateral                                     | Pool feed (via `_trackToken` → `addUnique`)                                                          | Yes                                                                                                                                        |
| Directional PnL token                          | Pool feed (via `_trackToken` → `addUnique`)                                                          | Yes (unless it is the collateral token)                                                                                                    |
| Non-directional market token ("funding token") | Pool feed (explicit `require(hasPriceFeed(fundingToken), TokenPriceFeedDoesNotExist(fundingToken))`) | No — validated only; activated lazily by NAV-time `addUnique` when funding first becomes non-zero, and by `claimFundingFees` at claim time |
| IndexToken                                     | GMX-side pricing only (`isIndexTokenPriced`)                                                         | No — it is never a pool balance                                                                                                            |

Fork tests assert that shorts on markets with a feedless market token revert `TokenPriceFeedDoesNotExist` and that the rejected admission is stateless (no tracked market, no app activation, no funds moved).

## GMX Callback Extension (EGmxCallback)

The `EGmxCallback` extension closes the two NAV gaps described above. It receives GMX `afterOrderExecution` callbacks from approved GMX controllers and writes two pieces of data into pool storage:

1. **`trackedMarkets`** — markets that currently have an open position or still owe claimable funding fees. `GmxLib` iterates this set at NAV time and queries `CLAIMABLE_FUNDING_AMOUNT` for both market tokens, so post-close funding fees remain visible.
2. **`claimableCollateralKeys`** — recorded `(market, token, timeKey)` keys where a decrease/liquidation/ADL created a non-zero `CLAIMABLE_COLLATERAL_AMOUNT`. `GmxLib` includes the remaining raw value of ordinary unvested buckets and applies GMX's factor/reduction/claimed math to adjusted buckets, so withheld rebates remain in NAV until they are claimed.

The callback is routed via `ExtensionsMap` with `shouldDelegatecall = true`, so it runs in the pool's storage context. Its `onlyGmxController` modifier rejects any caller that is not flagged as a `CONTROLLER` in the GMX `RoleStore`.

#### Scan Size

The callback indexes are **not hard-capped**. Their size is bounded in practice by two mechanisms:

- The 32 open-position limit keeps the number of actively traded markets small.
- `claimFundingFees` and `claimCollateral` prune entries as soon as the outstanding value is claimed, so the sets do not accumulate stale data.

In the worst case, the NAV scan grows linearly with the number of historic markets that still hold unclaimed funding or collateral for the pool.

### Tracking Markets at Increase Time

`AGmxV2.createOrder` adds the market to `trackedMarkets` immediately, even though increase orders do not use a per-order callback. If a future decrease callback fails (out-of-gas, keeper misconfiguration, etc.), the market is already known and funding fees can still be queried.

### Cleanup After Claims

To keep the NAV iteration set from growing unbounded, `AGmxV2` prunes storage when the pool owner claims:

- `claimFundingFees` removes the market from `trackedMarkets` if the pool has **no open position** on that market and **no outstanding claimable funding fees** for either token.
- `claimCollateral` removes the collateral key from `claimableCollateralKeys` once the remaining claimable amount is zero.
