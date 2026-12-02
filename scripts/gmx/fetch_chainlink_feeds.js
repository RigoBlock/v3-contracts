import fs from "fs";

const SOURCE =
  "https://docs.chain.link/data-feeds/price-feeds/addresses?network=arbitrum";
const OUTPUT = "scripts/gmx/feeds-arbitrum-mainnet.json";

const response = await fetch(SOURCE);
if (!response.ok)
  throw new Error(`Chainlink feed download failed: HTTP ${response.status}`);
const html = await response.text();
const feedPattern =
  /&quot;multiply&quot;:\[0,&quot;(\d+)&quot;\],&quot;name&quot;:\[0,&quot;([^&]+)&quot;\],&quot;pair&quot;:[\s\S]*?&quot;proxyAddress&quot;:\[0,&quot;(0x[a-fA-F0-9]{40})&quot;\][\s\S]{0,2000}?&quot;blockchainName&quot;:\[0,&quot;Arbitrum&quot;\]/g;
const feeds = [];
const seen = new Set();
for (const match of html.matchAll(feedPattern)) {
  const [, multiply, name, proxyAddress] = match;
  const decimals = Math.log10(Number(multiply));
  if (!Number.isInteger(decimals))
    throw new Error(`${name}: invalid decimal scaling ${multiply}`);
  const key = `${name}:${proxyAddress.toLowerCase()}`;
  if (seen.has(key)) continue;
  seen.add(key);
  feeds.push({ name: name.replaceAll("&amp;", "&"), proxyAddress, decimals });
}
if (feeds.length < 200)
  throw new Error(
    `Chainlink feed list looks incomplete: ${feeds.length} entries`,
  );
fs.writeFileSync(OUTPUT, JSON.stringify(feeds, null, 2));
console.log(`Wrote ${feeds.length} Arbitrum feeds to ${OUTPUT}`);
