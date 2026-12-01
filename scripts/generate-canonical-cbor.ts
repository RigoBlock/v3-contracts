import fs from "fs";
import path from "path";
import hre from "hardhat";
import { keccak256 } from "ethers";
import { splitBytecode, type BlobGap } from "../rocketh/cbor";
/**
 * Generates rocketh/canonical-cbor.json from an authoritative chain's deployment
 * records (default: mainnet).
 *
 * Why this exists
 * ---------------
 * CREATE2 addresses are a hash of the full init code, which contains one CBOR
 * metadata blob per embedded bytecode (a creation code that embeds runtime code
 * carries two). Those blobs' content hashes depend on the metadata JSON, which
 * Hardhat 3 namespaces differently from Hardhat 2 (`project/contracts/...`
 * source names, context-prefixed remappings — a build-info format contract that
 * cannot be configured away). Same source + same compiler settings therefore
 * produces different blobs under Hardhat 3, and a different CREATE2 address,
 * even though the executable bytecode is byte-identical.
 *
 * Cross-chain address parity ("Authority at 0xe351... on every chain") is a
 * protocol requirement for the core suite only (Authority, PoolRegistry, the
 * factories and proxies whitelisted in CANONICAL_CONTRACTS below). For each
 * whitelisted contract whose executable code is UNCHANGED since the
 * authoritative deployment, we canonicalize the metadata stamps: the deploy
 * pipeline swaps the artifact's blobs for the authoritative ones. The init
 * code then matches the already-deployed chains byte-for-byte and CREATE2
 * reproduces the same address. Contracts whose code legitimately changed
 * keep the current build's blobs: their metadata depends only on source +
 * settings (never on the chain), so every chain still computes the same
 * address for them. Extensions, adapters, the ExtensionsMap and the
 * implementation are intentionally NOT canonical — they ride every
 * deployment train and must keep the current build's metadata so a
 * recompiled contract is actually redeployed.
 *
 * Each entry records the solc version that produced the current build. This is
 * what makes the redeploy rule enforceable: bumping solc changes the metadata
 * even when the executable code is byte-identical, and the rule requires such
 * contracts to be redeployed with the new compiler (they may carry compiler
 * bug fixes invisible at source level). readArtifact refuses to restore blobs
 * across a compiler mismatch, so the new metadata takes effect and CREATE2
 * yields a fresh address. A solc bump on an extension therefore requires the
 * usual salt + VERSION bump (see AGENTS.md).
 *
 * Run this after deploying an upgrade to the authoritative chain so future
 * chains reproduce the new canonical addresses:
 *
 *   npx hardhat run scripts/generate-canonical-cbor.ts --network hardhat
 *
 * (CANONICAL_CHAIN env var overrides `mainnet`.)
 */

// Canonical-address preservation applies ONLY to the core protocol suite:
// Authority, PoolRegistry, and the factories/proxies that must sit at the same
// address on every chain. Extensions, adapters, the ExtensionsMap and the
// implementation are redeployed on every train anyway, so they always carry
// the current build's metadata — no blob restoration, and a solc bump flows
// straight into fresh CREATE2 addresses without any canonical bookkeeping.
const CANONICAL_CONTRACTS = new Set([
  "Authority",
  "PoolRegistry",
  "RigoblockGovernanceFactory",
  "RigoblockGovernanceProxy",
  "RigoblockPoolProxyFactory",
  "RigoblockPoolProxy",
]);

async function main() {
  const chain = process.env.CANONICAL_CHAIN || "mainnet";
  const dir = path.join("deployments", chain);
  const outPath = path.join("rocketh", "canonical-cbor.json");
  const out: Record<string, unknown> = fs.existsSync(outPath)
    ? JSON.parse(fs.readFileSync(outPath, "utf8"))
    : {};
  let matched = 0;
  let skipped = 0;

  // Records the compiler that produced the AUTHORITATIVE DEPLOYMENT, parsed
  // from the deployment record's buildInfoId (`solc-0_8_28-...`). The redeploy
  // rule compares it against the current build's compiler: bumping solc
  // changes the metadata even when the executable code is byte-identical, and
  // such contracts MUST be redeployed with the new compiler (readArtifact
  // refuses to restore blobs recorded under a different compiler version).
  // The short version is enough for the rule and avoids depending on old
  // build-info files still being present on disk. Falls back to the current
  // artifact's compiler for records that lack a buildInfoId.
  const solcVersionOf = (buildInfoId?: string): string | undefined => {
    const m = buildInfoId?.match(/^solc-(\d+_\d+_\d+)-/);
    return m ? m[1].replace(/_/g, ".") : undefined;
  };

  for (const file of fs.readdirSync(dir)) {
    if (!file.endsWith(".json")) continue;
    const name = file.replace(".json", "");
    if (!CANONICAL_CONTRACTS.has(name)) continue;
    const record = JSON.parse(fs.readFileSync(path.join(dir, file), "utf8"));
    if (!record.bytecode) continue;
    let artifact;
    try {
      artifact = await hre.artifacts.readArtifact(name);
    } catch {
      continue; // no matching artifact (e.g. imported deployment records)
    }
    const artifactBytecode =
      typeof artifact.bytecode === "string"
        ? artifact.bytecode
        : artifact.bytecode?.object;
    if (!artifactBytecode) continue;
    const recordInit = splitBytecode(record.bytecode.toLowerCase());
    const artifactInit = splitBytecode(artifactBytecode.toLowerCase());
    if (recordInit.skeleton !== artifactInit.skeleton) {
      console.log(
        `skip ${name}: executable code changed since the ${chain} deployment (new canonical address)`,
      );
      skipped++;
      continue;
    }
    const entry: Record<string, unknown> = {
      initSkeletonHash: keccak256("0x" + artifactInit.skeleton),
      initGaps: recordInit.gaps,
      solcVersion:
        solcVersionOf(record.buildInfoId) ??
        solcVersionOf(artifact.buildInfoId),
    };
    const recordDeployed = record.deployedBytecode?.toLowerCase();
    const artifactDeployed =
      artifact.deployedBytecode &&
      (typeof artifact.deployedBytecode === "string"
        ? artifact.deployedBytecode
        : artifact.deployedBytecode?.object);
    if (recordDeployed && artifactDeployed) {
      const recordRuntime = splitBytecode(recordDeployed);
      const artifactRuntime = splitBytecode(artifactDeployed);
      if (recordRuntime.skeleton === artifactRuntime.skeleton) {
        entry.deployedSkeletonHash = keccak256("0x" + artifactRuntime.skeleton);
        entry.deployedGaps = recordRuntime.gaps;
      }
    }
    out[name] = entry;
    matched++;
  }

  // Pool proxies are created by users through the factory, so they have no rocketh deployment
  // record. The first embedded metadata blob in the factory record belongs to the proxy. Reuse it
  // with the proxy's own artifact skeleton, allowing readArtifact and CREATE2 callers to derive
  // exactly the same proxy init code that the factory embeds.
  const factoryEntry = out.RigoblockPoolProxyFactory as
    | { initGaps: BlobGap[]; deployedGaps?: BlobGap[]; solcVersion?: string }
    | undefined;
  if (factoryEntry) {
    const proxyArtifact =
      await hre.artifacts.readArtifact("RigoblockPoolProxy");
    const proxyInit = splitBytecode(proxyArtifact.bytecode.toLowerCase());
    const proxyRuntime = splitBytecode(
      proxyArtifact.deployedBytecode.toLowerCase(),
    );
    const proxyMetadata = factoryEntry.initGaps[0]?.blob;
    if (
      proxyMetadata &&
      proxyInit.gaps.length === 1 &&
      proxyRuntime.gaps.length === 1
    ) {
      out.RigoblockPoolProxy = {
        initSkeletonHash: keccak256("0x" + proxyInit.skeleton),
        initGaps: [{ offset: proxyInit.gaps[0].offset, blob: proxyMetadata }],
        solcVersion: factoryEntry.solcVersion,
        deployedSkeletonHash: keccak256("0x" + proxyRuntime.skeleton),
        deployedGaps: [
          { offset: proxyRuntime.gaps[0].offset, blob: proxyMetadata },
        ],
      };
    } else {
      console.warn(
        "warn: could not derive canonical metadata for RigoblockPoolProxy",
      );
    }
  }

  for (const name of CANONICAL_CONTRACTS) {
    if (!(name in out)) {
      console.warn(
        `warn: whitelisted canonical contract "${name}" produced no entry ` +
          `(missing ${chain} deployment record or artifact, or executable ` +
          `code changed). Its canonical blobs were NOT regenerated — ` +
          `investigate before deploying fresh chains.`,
      );
    }
  }
  fs.writeFileSync(outPath, JSON.stringify(out, null, 2) + "\n");
  console.log(
    `wrote ${outPath}: ${matched} canonical blob sets (${skipped} changed contracts keep current blobs)`,
  );
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
