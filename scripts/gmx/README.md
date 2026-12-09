# GMX fallback feed maintenance scripts

This folder contains helper scripts for maintaining the hardcoded Chainlink
fallback feeds used by `GmxFallback.getFallbackPriceFeed()` for GMX
synthetic index tokens that have a Data Stream feed but no on-chain `priceFeed`.

## Workflow

1. **Discover missing feeds**

   ```bash
   node scripts/gmx/discover_gmx_missing_feeds.js
   ```

   Scans all live GMX markets on Arbitrum and writes
   `scripts/gmx/gmx_missing_feeds.json` with index tokens that cannot be priced
   by the GMX Chainlink provider.

2. **Match them to Chainlink USD aggregators**

   ```bash
   node scripts/gmx/fetch_chainlink_feeds.js
   node scripts/gmx/find_fallback_feeds.js <feeds-json-file>
   ```

   `fetch_chainlink_feeds.js` downloads the current official Chainlink Arbitrum
   registry into `scripts/gmx/feeds-arbitrum-mainnet.json`. The matcher resolves
   GMX's current `tokens.ts` format, including synthetic index-token addresses,
   and produces `scripts/gmx/gmx_fallback_feeds.json`.

   **Merging and pruning:** newly discovered entries are merged with existing
   mappings only while GMX cannot price them. Mappings are pruned when GMX's
   provider now has a price, when a feed proxy has no Arbitrum code, or when the
   index token is the zero address. Every selected proxy is checked on-chain
   before it can reach the generated registry.

3. **Compute GMX multipliers**

   ```bash
   node scripts/gmx/compute_multipliers.js
   ```

   Reads `gmx_fallback_feeds.json` and, for each entry, queries on Arbitrum:
   the Chainlink aggregator's `decimals()`, and GMX's on-chain
   `DATA_STREAM_MULTIPLIER` (`10^(42 - tokenDecimals)`) from the GMX
   DataStore. Token decimals are **always derived from GMX's on-chain
   config** — the script throws and refuses to write output if a token has
   no multiplier or a non-power-of-10 multiplier, so the exponent
   `60 - feedDecimals - tokenDecimals` can never silently fall back to a
   wrong default. Writes `scripts/gmx/gmx_fallback_feeds_with_multipliers.json`.

4. **Generate Solidity**

   ```bash
   node scripts/gmx/generate_gmx_fallback_solidity.js
   ```

   Patches `contracts/protocol/types/GmxFallback.sol` in-place (replacing
   only the body between `// GMX_FALLBACK_LOOKUP_START` and
   `// GMX_FALLBACK_LOOKUP_END` with a packed, batched lookup),
   regenerates `test/libraries/GmxFallback.t.sol`, and rewrites the marked
   section (`// GMX_FALLBACK_FORK_TESTS_START` /
   `// GMX_FALLBACK_FORK_TESTS_END`) inside `test/extensions/AGmxV2Fork.t.sol`,
   leaving the rest of that file untouched. Each entry is encoded as
   `uint168(feedAddress << 8 | exponent)`, where `multiplier = 10 ** exponent`.

   The generator emits raw formatting — always run Prettier afterwards,
   otherwise the committed files drift on every regeneration:

   ```bash
   npx prettier --write contracts/protocol/types/GmxFallback.sol \
     test/libraries/GmxFallback.t.sol test/extensions/AGmxV2Fork.t.sol
   ```

   Use `--stdout` to print the generated block instead of patching the file:

   ```bash
   node scripts/gmx/generate_gmx_fallback_solidity.js --stdout
   ```

5. **Verify contract sizes**

   Production deployments use 200 optimizer runs. Always check sizes with:

   ```bash
   SOLIDITY_SETTINGS='{"optimizer":{"enabled":true,"runs":200}}' npx hardhat compile
   npx hardhat codesize --skipcompile true
   ```

   The default Foundry profile (`optimizer_runs = 1_000_000` in `foundry.toml`)
   reports different bytecode sizes, so it must not be used for deployability checks.

## Notes

- The lookup is a **direct token-to-packed-feed mapping**. The
  `GMX_FALLBACK_LOOKUP_START` / `GMX_FALLBACK_LOOKUP_END` markers are required by
  the generator to replace only the lookup body; keep them in the contract.
- `getFallbackPriceFeed` returns a packed `Feed` (`uint168`);
  callers decode it as `address(feed) << 8 | exponent`, where `multiplier = 10 ** exponent`.
  The token address is the caller's input, so it is not copied back out.
- `test/libraries/GmxFallback.t.sol` is regenerated alongside the contract and
  asserts that every mapped token returns the correct feed address and exponent,
  while unmapped tokens return the zero feed address. The expected exponent is
  computed in the test as `60 - feedDecimals - tokenDecimals` to catch rogue
  multipliers produced by the script.
- The generated fork-test section inside `test/extensions/AGmxV2Fork.t.sol`
  (single suite `AGmxV2ForkTest`) verifies on an Arbitrum fork that each
  packed exponent matches GMX's own on-chain config: the Chainlink
  aggregator `decimals()` and the DataStore `DATA_STREAM_MULTIPLIER` (from
  which token decimals are derived as `42 - log10(multiplier)`). It also
  asserts end-to-end that the price returned by `getFallbackPrice` equals
  the live aggregator answer scaled by the derived multiplier, and that
  every mapped feed is fresh (within the 26h `_FALLBACK_HEARTBEAT` staleness
  bound, which exceeds the largest guarded feed heartbeat of 24h to absorb
  publication jitter on ordinary heartbeat rounds). This
  is the guard against a wrong multiplier ever reaching the contract again.
- **Pinned fork block.** The fork test uses `Constants.ARB_GMX_BLOCK`
  (`contracts/test/ForkBlocks.sol`), not the latest block: CI caches fork
  state keyed by the `ForkBlocks.sol` hash, so chain data is populated once
  when the block is bumped, not on every run. Bump the block deliberately and
  re-run the GMX fork suites (`AGmxV2ForkTest` in
  `test/extensions/AGmxV2Fork.t.sol` and `GmxLitPoolFork`). The test fails loudly, with a "bump
  `ForkBlocks.ARB_GMX_BLOCK`" hint, when a mapped token's feed or GMX multiplier
  did not exist at the pinned block — i.e. the token was listed after it.
  Regular block bumps also clear dead mappings: the freshness assertion fails
  at the new block for any feed that has gone stale (market delisted /
  Chainlink paused), prompting removal of the dead entry.
- **Provider feed removal.** `test_RemovedFallbackTokens_AreProviderPriced` in
  `test/extensions/GmxLitPoolFork.t.sol` checks that every token pruned from the
  fallback registry still has a non-zero GMX provider price at the pinned block.
  Re-run it whenever the fork pin is bumped: a failure identifies a pruned token
  whose GMX feed has since disappeared and whose fallback entry must be restored.
  This detects removals during fork-pin maintenance, not continuously between bumps.
- The function lives in `contracts/protocol/types/GmxFallback.sol`
  and is imported by both `GmxLib` (NAV calculations) and `GmxAdapterLib`
  (adapter order validation), so the fallback data is shared without forcing
  adapter-only helpers into the NAV code path.
- Adding many new tokens may eventually require moving the registry to an
  external module; the current design is intended to fit the release set.
- **Missing means unreadable by Rigoblock, not unpriced by GMX.** GMX primarily executes many
  markets with signed Chainlink Data Stream reports. Discovery only checks GMX's on-chain
  Chainlink provider, which Rigoblock can read during NAV. Data Stream-only markets are rejected
  by `AGmxV2.createOrder` unless a validated fallback entry exists, because NAV otherwise could
  not value their PnL. The fallback registry is not a list of all GMX markets.
- **Bug bounty scope.** The mapping is generated and verified against chain state at
  the pinned `Constants.ARB_GMX_BLOCK`. Mapping changes that result solely from bumping the
  pinned block (stale Chainlink Data Streams, GMX deprecating synthetic tokens) are
  informative maintenance and out of scope of the bug bounty program; wrong
  multipliers/feeds relative to on-chain GMX config at the pinned block are in scope.
