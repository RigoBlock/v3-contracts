# GMX v2 Perpetuals Integration

This directory documents the GMX v2 perpetuals adapter integration with the Rigoblock Smart Pool protocol.

## Overview

The GMX v2 integration allows Rigoblock pool owners to trade perpetual futures via the GMX v2 DEX on **Arbitrum One only** (`chainId = 42161`). Positions are opened through an **adapter** pattern — the pool's collateral stays in the pool until an order is submitted, and GMX handles keeper execution.

## Architecture

```
Pool Owner → SmartPool.fallback()
              ↓ delegatecall (via Authority adapter registry)
           AGmxV2.createIncreaseOrder()
              ↓ direct call
           GMX ExchangeRouter.createOrder()
              ↓ transfers collateral to OrderVault
           [GMX Keeper executes order at next oracle update]
              ↓ position opened
           GMX DataStore stores position key
              ↓ EApps.getAppTokenBalances() queries
           GMX Reader.getAccountPositions() → NAV inclusion
```

## Key Components

| Component        | File                                                            | Role                                   |
| ---------------- | --------------------------------------------------------------- | -------------------------------------- |
| `AGmxV2`         | `contracts/protocol/extensions/adapters/AGmxV2.sol`             | Adapter: order management              |
| `IAGmxV2`        | `contracts/protocol/extensions/adapters/interfaces/IAGmxV2.sol` | Adapter interface                      |
| `EApps` family   | `contracts/protocol/extensions/EApps*.sol` (base, `EAppsArbitrum`, `EAppsHyperliquid`, `EAppsLighter`) | Extensions: per-call position valuation |
| `gmx-synthetics` | `lib/gmx-synthetics/` (pinned submodule)                        | Unchanged GMX types and interfaces     |
| v2.2.1 ABI       | `lib/gmx-synthetics/` at `2026-10-23-deployments`           | Current Reader/Router ABI definitions |

## Deployed Addresses (Arbitrum One)

| Contract                      | Address                                      |
| ----------------------------- | -------------------------------------------- |
| ExchangeRouter                | `0x6776c2b52179BC737193DE3bc75262681006AA27` |
| DataStore                     | `0xFD70de6b91282D8017aA4E741e9Ae325CAb992d8` |
| Reader                        | `0xAda708aFf0f1D784D28cd8Ff4d6D977fF9599e5D` |
| Chainlink Price Feed Provider | `0x90218fbb064b1475E4382b041Cc7ccF08AF718B0` |
| Referral Storage              | `0xe6fab3F0c7199b0d34d7FbE83394fc0e0D06e99d` |

> **GMX v2.2.1 (October 2026 deployment):** the retired v2.2c Router and Reader were replaced.
> OrderHandler and OrderVault are resolved dynamically through the Router. DataStore, RoleStore,
> ReferralStorage, ChainlinkPriceFeedProvider, and WETH are unchanged. The adapter's `updateOrder`
> keeps its existing external selector and forwards `NoSwap` through the new v2.2.1 Router method.

## GMX Interface Source

All GMX types and methods are imported from the pinned `lib/gmx-synthetics` submodule at the
`2026-10-23-deployments` branch. Its release-candidate commit includes the complete v2.2.1 position,
position-fee, Reader, and ExchangeRouter layouts and the matching deployment JSON. The older `main`
and `release_2.2.1` branches lack the final capped-PnL fields, while `2026-10-23-deployments/docs`
alone is only the address reference, not a substitute for the source pin.

**USDG markets:** GMX prices USDG, but the Rigoblock pool oracle currently has no USDG conversion
path, so `createIncreaseOrder` rejects them with `TokenPriceFeedDoesNotExist`. There is no
hard-coded market block: once a USDG feed is initialized, direct USDG-collateral orders use the
existing dynamic feed checks and NAV conversion. GMX's USDC/USDG pool is **swap-only**, not a
Rigoblock perp market: it appears only as collateral-conversion `swapPath` when entering or leaving
a TOKEN/USD [USDG] perp with USDC collateral. That conversion is a separate feature and remains
unsupported while the adapter enforces an empty `swapPath` and `NoSwap`.

---

For details on NAV accounting, see [nav-accounting.md](./nav-accounting.md).  
For details on the hardcoded fallback feeds for synthetic index tokens, see
`scripts/gmx/README.md` and the "Fallback Chainlink Feeds" section in
[nav-accounting.md](./nav-accounting.md).  
For security analysis, see [security.md](./security.md).
