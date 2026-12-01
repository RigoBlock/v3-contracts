# Technical Implementation Guide

## Overview

This guide covers the technical implementation of the Across Protocol integration for Rigoblock Smart Pools using the VS-only model.

## Architecture

### Components

1. **AIntents.sol** (Source Chain Adapter)
   - Path: `contracts/protocol/extensions/adapters/AIntents.sol`
   - Initiates cross-chain transfers via Across `depositV3()`
   - Writes negative Virtual Supply for Transfer mode
   - Validates NAV impact for Sync mode

2. **ECrosschain.sol** (Destination Chain Extension)
   - Path: `contracts/protocol/extensions/ECrosschain.sol`
   - Entry point: `donate()` (called via Across MulticallHandler's encoded multicall)
   - `handleV3AcrossMessage()` lives on the Across MulticallHandler (external), not on the pool
   - Writes positive Virtual Supply for Transfer mode
   - Validates NAV integrity

3. **VirtualStorageLib.sol** (Storage Library)
   - Path: `contracts/protocol/libraries/VirtualStorageLib.sol`
   - Manages Virtual Supply storage slot
   - Provides `getVirtualSupply()` and `updateVirtualSupply()`

4. **NavImpactLib.sol** (NAV Validation)
   - Path: `contracts/protocol/libraries/NavImpactLib.sol`
   - Validates Sync mode NAV impact
   - Enforces `1/MINIMUM_SUPPLY_RATIO` effective supply constraint (see `NavImpactLib.sol` for the current numeric value)

## Transfer Flow

### Source Chain (AIntents)

`AIntents.depositV3` is a documented exception to Rigoblock's external-interface parity rule. Across exposes twelve flat parameters; the adapter accepts one `AcrossParams` tuple with the same fields in the same order because the flat-parameter wrapper does not compile with the production no-`viaIR` settings. The selector intentionally differs. Clients must encode `IAIntents.AcrossParams`, not Across's flat-parameter calldata. See "External protocol interface parity" in `docs/DEVELOPER_GUIDE.md`.

```solidity
function depositV3(AcrossParams calldata params) external {
    // 1. Validate bridgeable token pair
    CrosschainLib.validateBridgeableTokenPair(params.inputToken, params.outputToken);

    // 2. Parse source parameters
    SourceMessageParams memory sourceParams = abi.decode(params.message, (SourceMessageParams));

    // 3. Build multicall instructions for destination
    Instructions memory instructions = _buildMulticallInstructions(params, sourceParams);

    // 4. Handle source-side adjustments
    if (sourceParams.opType == OpType.Transfer) {
        _handleSourceTransfer(params);  // Writes negative VS
        params.depositor = EscrowFactory.deployEscrow(address(this), OpType.Transfer);
    } else if (sourceParams.opType == OpType.Sync) {
        NavImpactLib.validateNavImpact(...);  // No VS adjustment
        params.depositor = address(this);
    }

    // 5. Execute Across deposit
    _acrossSpokePool.depositV3{value: sourceParams.sourceNativeAmount}(...);
}
```

### Destination Chain (ECrosschain)

The destination flow uses the Across MulticallHandler (external contract):

```
SpokePool → MulticallHandler.handleV3AcrossMessage(outputToken, amount, relayer, encodedInstructions)
  → MulticallHandler executes encoded multicall:
    1. pool.donate(token, 1, params)     // Phase 1: snapshot balance + NAV
    2. IERC20.transfer(pool, amount)     // Transfer tokens to pool
    3. handler.drainLeftoverTokens(...)  // Drain any surplus
    4. pool.donate(token, amount, params) // Phase 2: process donation + VS update
```

`ECrosschain.donate()` is the actual pool entry point (called via delegatecall):

```solidity
function donate(
  address token,
  uint256 amount,
  DestinationMessageParams calldata params
) external {
  // `donate()` is non-payable; the actual token transfer to the pool happens between the
  // two `donate()` calls (or the pool already holds the tokens). Native currency reads use
  // address(this).balance so the extension stays consistent with the CrosschainLib allowlist:
  // address(0) is rejected in phase 2 by `CrosschainLib.isAllowedCrosschainToken`, not by an
  // early phase-1 guard. This keeps the option open if the library is ever updated to accept
  // native ETH on the destination side, without the extension contradicting that allowlist.
  // Phase 1 (amount == 1): Store initial balance, NAV and total assets
  // Phase 2: Process donation
  //   - Validate balance delta >= amount
  //   - If Transfer mode: write positive VS (_updateVirtualSupply)
  //   - If Sync mode: no VS adjustment
  //   - If shouldUnwrapNative: cannot unwrap the pool's base token itself
  //   - Validate NAV integrity
  //   - Validate NAV per share did not decrease (protects against interleaved
  //     mint/burn or any future operation that changes the supply/asset ratio)
}
```

**Security note:** the phase-2 donation enforces `navParams.unitaryValue >= storedNav`.
This closes the "phantom virtual supply" attack where a caller interleaves a share-issuing
operation (e.g. `mint`) between the two `donate()` phases: the interleaved mint satisfies
the asset-equality check with the caller's own deposit, but the subsequent positive
virtual-supply write would lower NAV per share. The per-share invariant detects that
manipulation without having to enumerate callers.

**Hyperliquid settlement lock (issue #959):** on HyperEVM, `donate` routes both phases
through `updateUnitaryValue()`, which is the single method exempt from the Hyperliquid
settlement lock (`HyperliquidLib.assertNavUnlocked`, asserted in the `HYPERLIQUID` branch
of `EApps`). Fills are therefore never blocked by the lock. Details and regression tests:
[`docs/hyperliquid/INTEGRATION.md`](../hyperliquid/INTEGRATION.md) ("Cross-chain donate
exemption"). Note that an interleaved Hyperliquid deposit between the two phases still
reverts with `NavManipulationDetected` from the NAV-integrity check — see "Robustness of
the cross-chain fill" in that document for why legitimate fills can never hit this path.

## Pre-existing Balance Handling in `donate()`

When `donate()` activates a token that was not previously in the pool's active set,
the token's full balance (pre-existing `storedBalance` plus the newly received `amountDelta`)
becomes part of NAV. The NAV integrity check therefore credits the pre-existing balance
in `expectedAssets` so that the strict equality with `netTotalValue` holds.

```solidity
uint256 tokenAmount = amountDelta;
if (!previouslyActive) {
    if (isUnwrap) {
        tokenAmount = address(this).balance; // full native balance is now counted
    } else {
        tokenAmount += storedBalance; // full standard-token balance is now counted
    }
}
```

This applies to **standard tokens** (locked balance, activation flag, and conversion token
are all the same) and to the **wrapped-native unwrap path** (final conversion token is
native, so the full native balance is counted).

### Wrapped-native Unwrap Exception

When the incoming token is the chain's wrapped native token and `shouldUnwrapNative` is true,
the extension withdraws only the **newly received `amountDelta`** and rewrites the accounting
token to native (`address(0)`). The pre-existing WETH balance is intentionally **not**
unwrapped and therefore must **not** be added to the native expected assets. However, native
is the token that is actually becoming active, so the **full current native balance**
after the withdraw must be counted:

- `storedBalance` describes WETH at lock time and is **not** used for native.
- `previouslyActive` describes native after the rewrite.
- The correction uses the full native balance (`address(this).balance` after the withdraw),
  which is `pre-existing native + any native received between lock and finalize + amountDelta`.

#### Why we cannot use only the WETH balance delta

A WETH-only check would compare `IERC20(wrappedNative).balanceOf(pool)` before and after the
donate flow and ignore native. That is off-spec because in the unwrap path the token being
activated is **native**, not WETH. The spec requires counting the full balance of the token
that becomes active. If the pool already held native while native was inactive, a WETH-only
check would exclude that pre-existing native balance from `expectedAssets` while `netTotalValue`
counts it, causing the strict equality to fail. The implementation therefore reads
`address(this).balance` after the withdraw, which naturally equals `pre-existing native +
amountDelta` and matches what `netTotalValue` will observe once native becomes active.

The result is that a pool can hold WETH dust and still receive unwrapping cross-chain
deliveries; only the bridge amount is converted to native, while any pre-existing WETH
remains untouched. Native pre-balances are not separately locked (the lock is taken against
WETH), so the correction uses the current native balance at validation time. This is
consistent with the standard-token rule: when a token becomes active, its full current
balance is counted in `expectedAssets`. Any ETH that entered the pool between the lock and
validation is therefore included in both `expectedAssets` and `netTotalValue`, preserving
the strict equality.

#### Why the latest native balance does not open an accounting gap

Using the current `address(this).balance` means any native ETH that is sent to the pool
between the lock and the finalize call is included in the NAV integrity check. When native
was **inactive** before the donation this is deliberate and safe:

1. **Both sides of the equation see the same balance.** `expectedAssets` uses
   `address(this).balance`; `netTotalValue` is recomputed by `updateUnitaryValue()` after the
   withdraw and also sees that same balance. The strict equality therefore still holds.
2. **Virtual supply is not inflated.** `_updateVirtualSupply()` uses the bridge `amount`
   from calldata, not the native balance. An interleaved native transfer increases NAV but
   does not mint new shares or virtual supply; it is a NAV-per-share increase for existing
   holders.
3. **No reentrancy vector.** `donate()` is guarded by `nonReentrant`. A plain native transfer
   with empty calldata only increases the balance and cannot reenter the donation flow.

If an attacker sends native ETH between the two phases while native is inactive, the worst
outcome is a donation to existing shareholders, not a manipulation of NAV accounting or
virtual supply.

**Edge case:** if native was **already active** before the donation, the correction is not
applied (`previouslyActive == true`), so an interleaved native transfer changes `netTotalValue`
without changing `expectedAssets` and the strict equality reverts. This is a temporary denial
of service on the unwrapping path, not a fund-loss bug. It requires native to be active and
an untrusted party to insert a native transfer between the lock and finalize calls.

## Virtual Supply Management

### Storage

```solidity
// VirtualStorageLib.sol
bytes32 internal constant VIRTUAL_SUPPLY_SLOT =
    bytes32(uint256(keccak256("pool.proxy.virtual.supply")) - 1);

function getVirtualSupply() internal view returns (int256 virtualSupply) {
    bytes32 slot = VIRTUAL_SUPPLY_SLOT;
    assembly { virtualSupply := sload(slot) }
}

function updateVirtualSupply(int256 adjustment) internal {
    bytes32 slot = VIRTUAL_SUPPLY_SLOT;
    int256 current;
    assembly { current := sload(slot) }
    int256 updated = current + adjustment;
    assembly { sstore(slot, updated) }
}
```

### Source Chain Logic

```solidity
// AIntents._handleSourceTransfer()
function _handleSourceTransfer(AcrossParams memory params) private {
  // Get output value in base token terms
  (uint256 outputValueInBase, ) = _getOutputValueInBase(params);

  // Update NAV and get pool state
  NetAssetsValue memory navParams = ISmartPoolActions(address(this))
    .updateUnitaryValue();
  uint8 poolDecimals = StorageLib.pool().decimals;

  // Calculate shares leaving: outputValue / NAV
  int256 sharesLeaving = ((outputValueInBase * (10 ** poolDecimals)) /
    navParams.unitaryValue).toInt256();

  // Write negative VS
  (-sharesLeaving).updateVirtualSupply();
}
```

### Destination Chain Logic

```solidity
// ECrosschain._handleTransferMode()
function _handleTransferMode(...) private {
    // Convert amount to base token value
    uint256 amountValueInBase = IEOracle(address(this)).convertTokenAmount(token, amount.toInt256(), baseToken).toUint256();

    // Get current VS state
    int256 currentVS = VirtualStorageLib.getVirtualSupply();
    uint256 storedNav = TransientStorage.getStoredNav();

    // Calculate shares arriving: amountValue / NAV
    int256 sharesArriving = ((amountValueInBase * (10 ** poolDecimals)) / storedNav).toInt256();

    // If negative VS exists, clear it first
    if (currentVS < 0) {
        // Arriving shares may partially or fully clear negative VS
        sharesArriving.updateVirtualSupply();
    } else {
        // Add positive VS
        sharesArriving.updateVirtualSupply();
    }
}
```

## NAV Calculation with Virtual Supply

### Effective Supply

```solidity
// MixinPoolTokens._calculateUnitaryValue()
int256 virtualSupply = VirtualStorageLib.getVirtualSupply();

// Effective supply includes virtual supply (can be negative or positive)
int256 effectiveSupply = int256(poolTokens().totalSupply) + virtualSupply;

// Safety check: effective supply must be positive
if (effectiveSupply <= 0) {
    // Use graceful degradation
    return nav / totalSupply;  // Ignore VS
}

unitaryValue = nav / uint256(effectiveSupply);
```

### Effective Supply Constraint

```solidity
// NavImpactLib.validateSupply()
int256 currentVS = VirtualStorageLib.getVirtualSupply();
int256 sharesLeaving = (outputValue * 10**decimals / nav).toInt256();

int256 newVS = currentVS - sharesLeaving;  // More negative
int256 effectiveSupply = int256(totalSupply) + newVS;

// Must maintain at least 1/MINIMUM_SUPPLY_RATIO of total supply.
// The numeric value of MINIMUM_SUPPLY_RATIO is defined in NavImpactLib.sol.
require(effectiveSupply >= int256(totalSupply / MINIMUM_SUPPLY_RATIO), EffectiveSupplyTooLow());
```

## Operation Types

### Transfer Mode (NAV-neutral)

```
Source:
  - Writes negative VS (shares leaving)
  - NAV unchanged (value decreases, supply decreases proportionally)
  - Uses escrow as depositor (for NAV-neutral refunds)

Destination:
  - Writes positive VS (shares arriving)
  - NAV unchanged (value increases, supply increases proportionally)
  - Validates NAV integrity
```

### Sync Mode (NAV-impacting)

```
Source:
  - No VS adjustment
  - NAV decreases (tokens leave, supply unchanged)
  - Pool is depositor (direct refund)

Destination:
  - No VS adjustment
  - NAV increases (tokens arrive, supply unchanged)
  - Validates within tolerance
```

## Security Considerations

### Permissionless Entry Point

`ECrosschain.donate()` is intentionally a permissionless function: it can be called by the
Across MulticallHandler, an escrow contract, or anyone with whitelisted tokens to donate.
Restricting callers to Across infrastructure would not close the attack surface, because
the same two-phase sequence can be encoded as a valid cross-chain message from another
chain. The safety invariant therefore lives inside the donation logic, not in a caller
allowlist.

### Donation Lock

```solidity
// Prevent reentrancy and manipulation
function setDonationLock(uint256 amount) internal {
  if (amount == 1) {
    // First call - store state
    TransientStorage.storeNav(currentNav);
    return;
  }
  // Second call - process donation
  require(getDonationLock() > 0, NoDonationInProgress());
}
```

### NAV Manipulation Detection

```solidity
// Validate no unexpected NAV changes during donation
require(netTotalValue >= expectedAssets, NavManipulationDetected(expectedAssets, netTotalValue));
require(netTotalValue - expectedAssets <= 1, NavManipulationDetected(expectedAssets, netTotalValue));
```

The check compares the fresh NAV against the lock-time snapshot plus the converted donation.
An exact-equality check here is wrong: the two sides group the oracle's fixed-point conversion
differently. The snapshot (taken by `updateUnitaryValue()` at lock) converts the donated token's
pre-existing balance `D` together with the rest of the book, while the validation converts only the
donated delta `X`. Since the oracle floors each conversion (`FullMath.mulDiv` at `EOracle`), the
floor-sum inequality applies at an unchanged price (both calls run in the same transaction):

```
floor(D*p) + floor(X*p) <= floor((D+X)*p) <= floor(D*p) + floor(X*p) + 1
```

So the two sides can legitimately differ by exactly 1 wei whenever `frac(D*p) + frac(X*p) >= 1`.
This fired in production (BSC, block 120895984): a vault already holding an active USDC dust
balance reverted a legitimate Across fill with `NavManipulationDetected`, and the solver's
simulation kept reverting on every retry with the same (D, X, price).

The tolerance is one-directional: floor rounding can only push fresh NAV _above_ the reconstructed
expectation, never below it. The first require therefore rejects any negative delta, however small:
a deficit of even 1 wei means value left the pool between lock and finalize (manipulation), it
cannot be rounding. The second require bounds the positive rounding gap at 1 wei. This holds for
every path, including WETH unwrap (the unwrapped native amount is converted with the same floor on
both sides).

The 1-wei tolerance does not weaken the check: any real manipulation (interleaved swap, mint,
burn, token movement, oracle tick change) moves NAV by far more than 1 wei, and the
`unitaryValue >= storedNav` guard below still blocks any dilution of existing holders.

Regression coverage: `ECrosschainUnit.t.sol` (`RoundingBound_DustyActiveToken` for the +1 wei
gap, `NullDelta_DustyActiveToken` for the exact-match case, `NegativeDeltaOneWei_Reverts` for
the one-directional bound), `ECrosschainFuzz.t.sol` (`WethDustActiveToken`),
`ECrosschainNavRoundingFork.t.sol` (real BackGeoOracle, engineered 1-wei gap, plus a manipulation
soundness test), and `ECrosschainUnwrapWethPrebalanceFork.t.sol` (native-balance correction,
including the `±1` wei unwrap case).

```solidity
// Any interleaved operation that affects the supply/asset ratio must not reduce unitary NAV.
require(navParams.unitaryValue >= storedNav, NavDecreased(storedNav, navParams.unitaryValue));
```

## Testing

### Unit Tests

```bash
# Run all Across tests
forge test --match-path "test/extensions/*" -vv

# Run specific VS model tests
forge test --match-contract VSOnlyModelForkTest -vvv
```

### Fork Tests

```bash
# Test on Arbitrum fork
forge test --match-path test/extensions/AIntentsRealFork.t.sol --fork-url $ARBITRUM_RPC_URL -vvv
```

## Gas Costs

| Operation            | Gas Cost |
| -------------------- | -------- |
| Source VS write      | ~5,000   |
| Destination VS write | ~5,000   |
| NAV calculation      | ~3,000   |
| Total per transfer   | ~13,000  |

## Deployment

1. Deploy AIntents adapter with SpokePool address
2. Register in Authority
3. Deploy ECrosschain extension with SpokePool and MulticallHandler addresses
4. Register in ExtensionsMap
5. Test end-to-end transfer
