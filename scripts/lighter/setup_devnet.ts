import fs from "node:fs";
import { network } from "hardhat";
import { NETWORK_FEE_CAPS } from "../../src/utils/networkFees";
import { readArtifact } from "../../rocketh/artifacts.js";

const CHAIN_ID = 19529;
const DEPLOYMENTS = "deployments/lighterevm-devnet";
const USDC = "0x53364C499376d259a9C4332255CBFaF3ea14d678";
const LIGHTER_PERPS = 1n << 4n;

function deployment(name: string) {
  return JSON.parse(fs.readFileSync(`${DEPLOYMENTS}/${name}.json`, "utf8"));
}

async function main() {
  const { ethers } = await network.getOrCreate();
  const { chainId } = await ethers.provider.getNetwork();
  if (chainId !== BigInt(CHAIN_ID))
    throw new Error(`Expected Lighter devnet, got ${chainId}`);

  const [signer] = await ethers.getSigners();
  const deployer = await signer.getAddress();
  const feeCaps = NETWORK_FEE_CAPS["lighterevm-devnet"];
  const overrides = {
    maxFeePerGas: feeCaps.maxFeePerGas,
    maxPriorityFeePerGas: feeCaps.maxPriorityFeePerGas,
  };
  const at = (name: string, address?: string) => {
    const artifact = deployment(name);
    return new ethers.Contract(
      address ?? artifact.address,
      artifact.abi,
      signer,
    );
  };
  const send = async (label: string, transaction: Promise<any>) => {
    const tx = await transaction;
    console.log(`${label}: ${tx.hash}`);
    await tx.wait();
  };

  const authority = at("Authority");
  const factory = at("RigoblockPoolProxyFactory");
  const implementation = deployment("SmartPool").address;
  const multicall = deployment("AMulticall").address;
  const lighterContract = at("ALighter");
  const lighter = lighterContract.target as string;

  if (!(await authority.isWhitelister(deployer))) {
    await send(
      "setWhitelister",
      authority.setWhitelister(deployer, true, overrides),
    );
  }
  if (!(await authority.isWhitelistedFactory(factory.target))) {
    await send(
      "setFactory",
      authority.setFactory(factory.target, true, overrides),
    );
  }
  const ensureAdapter = async (label: string, adapter: string) => {
    try {
      await authority.setAdapter.staticCall(adapter, true);
      await send(label, authority.setAdapter(adapter, true, overrides));
    } catch (error) {
      if (!String(error).includes("ALREADY_WHITELISTED_ERROR")) throw error;
    }
  };
  await ensureAdapter("authorize AMulticall", multicall);
  await ensureAdapter("authorize ALighter", lighter);

  if (
    (await factory.implementation()).toLowerCase() !==
    implementation.toLowerCase()
  ) {
    await send(
      "setImplementation",
      factory.setImplementation(implementation, overrides),
    );
  }

  const selectors = new Map<string, string>([
    ["0xac9650d8", multicall],
    ["0x5ae401dc", multicall],
    ["0x1f0464d1", multicall],
  ]);
  for (const name of [
    "sendToCore",
    "sendToEvm",
    "createOrder",
    "cancelOrder",
    "cancelAllOrders",
  ]) {
    selectors.set(
      lighterContract.interface.getFunction(name).selector,
      lighter,
    );
  }
  for (const [selector, adapter] of selectors) {
    const current = await authority.getApplicationAdapter(selector);
    if (current.toLowerCase() === adapter.toLowerCase()) continue;
    if (current !== ethers.ZeroAddress) {
      await send(
        `removeMethod ${selector}`,
        authority.removeMethod(selector, current, overrides),
      );
    }
    await send(
      `addMethod ${selector}`,
      authority.addMethod(selector, adapter, overrides),
    );
  }

  for (const selector of ["0x8a7da422", "0x736fd6b3", "0x4c42c739"]) {
    const current = await authority.getApplicationAdapter(selector);
    if (current === ethers.ZeroAddress) continue;
    await send(
      `remove retired method ${selector}`,
      authority.removeMethod(selector, current, overrides),
    );
  }

  const proxyArtifact = await readArtifact("RigoblockPoolProxy");
  const salt = ethers.keccak256(
    ethers.AbiCoder.defaultAbiCoder().encode(
      ["string", "address"],
      ["Lighter Test", deployer],
    ),
  );
  const poolAddress = ethers.getCreate2Address(
    factory.target as string,
    salt,
    ethers.keccak256(proxyArtifact.bytecode),
  );
  if ((await ethers.provider.getCode(poolAddress)) === "0x") {
    await send(
      "create tester pool",
      factory.createPool("Lighter Test", "LTEST", USDC, overrides),
    );
  }
  console.log(`Tester pool: ${poolAddress}`);

  const pool = at("SmartPool", poolAddress);
  console.log(`Pool VERSION: ${await pool.VERSION()}`);
  const poolUpgrade = at("EUpgrade", poolAddress);
  try {
    await poolUpgrade.upgradeImplementation.staticCall();
    await send(
      "upgrade tester pool",
      poolUpgrade.upgradeImplementation(overrides),
    );
  } catch (error) {
    if (!String(error).includes("EUpgradeImplementationIsSameAsCurrent"))
      throw error;
  }
  const usdc = new ethers.Contract(
    USDC,
    [
      "function balanceOf(address) view returns (uint256)",
      "function transfer(address,uint256) returns (bool)",
      "function approve(address,uint256) returns (bool)",
    ],
    signer,
  );
  if ((await pool.getActiveApplications()) & LIGHTER_PERPS) {
    const apps = await at(
      "EAppsLighter",
      poolAddress,
    ).getAppTokenBalances.staticCall(LIGHTER_PERPS);
    console.log("Lighter app balances:", apps);
    return;
  }
  const balance = await usdc.balanceOf(deployer);
  if (balance < 100_000_000n) {
    console.log(
      "Deployer has fewer than 100 wUSDC; skipping tester-pool funding and Core deposit",
    );
    return;
  }

  await send(
    "fund tester pool",
    usdc.transfer(poolAddress, 100_000_000n, overrides),
  );
  await send(
    "approve pool mint",
    usdc.approve(poolAddress, 100_000_000n, overrides),
  );
  await send(
    "mint tester shares",
    pool.mint(deployer, 100_000_000n, 0, overrides),
  );
  await send(
    "deposit 50 wUSDC to Core",
    lighterContract
      .attach(poolAddress)
      .sendToCore(3, poolAddress, false, 50_000_000n, 0, overrides),
  );

  await new Promise((resolve) => setTimeout(resolve, 15_000));
  await send("settle Lighter NAV", pool.updateUnitaryValue(overrides));
  const apps = await at(
    "EAppsLighter",
    poolAddress,
  ).getAppTokenBalances.staticCall(LIGHTER_PERPS);
  console.log("Lighter app balances:", apps);
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
