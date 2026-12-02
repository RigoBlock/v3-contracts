import fs from "fs";
import { ethers } from "ethers";

const OUTPUT = "scripts/gmx/gmx_fallback_feeds.json";

const missing = JSON.parse(
  fs.readFileSync("scripts/gmx/gmx_missing_feeds.json", "utf8"),
).missing;
const missingSet = new Set(missing.map((a) => a.toLowerCase()));

// Usage: node scripts/gmx/find_fallback_feeds.js <feeds-json-file>
// feeds-json-file: local Chainlink feeds list (e.g., scripts/gmx/feeds-arbitrum-mainnet.json)
const feedsFile = process.argv[2] || "scripts/gmx/feeds-arbitrum-mainnet.json";
const provider = new ethers.JsonRpcProvider("https://arb1.arbitrum.io/rpc");

const tokensText = fs.readFileSync(
  "lib/gmx-synthetics/config/tokens.ts",
  "utf8",
);
const arbitrumBlock = tokensText.split("arbitrum:")[1].split("avax:")[0];
const tokenRegex = /([A-Z][A-Z0-9._]*):\s*\{([\s\S]*?)\n\s*\},?/g;
const indexToSymbol = {};
for (const match of arbitrumBlock.matchAll(tokenRegex)) {
  const [symbol, body] = [match[1], match[2]];
  const configuredAddress = body.match(/address:\s*"(0x[a-fA-F0-9]{40})"/)?.[1];
  const syntheticHash = ethers.keccak256(
    ethers.AbiCoder.defaultAbiCoder().encode(
      ["uint256", "string"],
      [42161, symbol],
    ),
  );
  const indexToken =
    configuredAddress ?? ethers.getAddress(`0x${syntheticHash.slice(-40)}`);
  if (indexToken === ethers.ZeroAddress) continue;
  if (missingSet.has(indexToken.toLowerCase())) {
    indexToSymbol[indexToken.toLowerCase()] = {
      symbol,
      market: "",
      comment: symbol,
    };
  }
}

console.log(
  `Mapped ${Object.keys(indexToSymbol).length} missing tokens to symbols`,
);

const feeds = JSON.parse(fs.readFileSync(feedsFile, "utf8"));

// Preserve previously-discovered or manually-added entries only while GMX still
// cannot price them. Entries whose provider now has a price are deliberately pruned.
let existing = [];
if (fs.existsSync(OUTPUT)) {
  existing = JSON.parse(fs.readFileSync(OUTPUT, "utf8"));
  if (!Array.isArray(existing)) existing = [];
}
const merged = {};
for (const e of existing) {
  const key = e.indexToken.toLowerCase();
  if (key === ethers.ZeroAddress || !missingSet.has(key)) continue;
  if ((await provider.getCode(e.feedAddress)) === "0x") {
    console.log(`DROP ${e.symbol}: feed proxy has no Arbitrum code`);
    continue;
  }
  merged[key] = e;
}

const results = [];
for (const [indexToken, info] of Object.entries(indexToSymbol)) {
  const symbol = info.symbol;
  // Find a USD feed for this symbol
  const base = symbol.replace(/\.e$/, "");
  const nameRegex = new RegExp(
    `^${base.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\s*/\\s*USD`,
  );
  const feed = feeds.find(
    (f) =>
      f.proxyAddress && f.contractType !== "verifier" && nameRegex.test(f.name),
  );

  if (feed) {
    if ((await provider.getCode(feed.proxyAddress)) === "0x") {
      console.log(
        `No deployed Arbitrum feed for ${symbol}: ${feed.proxyAddress}`,
      );
      continue;
    }
    const key = indexToken.toLowerCase();
    const discovered = {
      indexToken: ethers.getAddress(indexToken),
      symbol,
      market: info.market,
      feedAddress: feed.proxyAddress,
      feedName: feed.name,
      decimals: feed.decimals || 8,
    };
    const previous = merged[key];
    if (!previous) {
      console.log(
        `NEW  ${symbol} ${discovered.indexToken} -> ${feed.proxyAddress}`,
      );
    } else if (
      previous.feedAddress.toLowerCase() !== feed.proxyAddress.toLowerCase()
    ) {
      console.log(
        `UPD  ${symbol} ${discovered.indexToken} -> ${feed.proxyAddress}`,
      );
    }
    merged[key] = discovered;
  } else {
    console.log(`No Chainlink USD feed for ${symbol} (${info.comment})`);
  }
}

for (const e of Object.values(merged)) {
  results.push(e);
}

fs.writeFileSync(OUTPUT, JSON.stringify(results, null, 2));
console.log(`Wrote ${results.length} fallback feeds to ${OUTPUT}`);
for (const r of results) {
  console.log(`${r.symbol} ${r.indexToken} -> ${r.feedAddress}`);
}
