import { expect } from "chai";
import { network } from "hardhat";
import {
  encodeBytes32String,
  keccak256,
  parseEther,
  toUtf8Bytes,
} from "ethers";
import { connect, getFixedGasSigners } from "../shared/helper";
import { createFixture } from "../utils/fixtures";
import {
  ProposedAction,
  StakeInfo,
  StakeStatus,
  TimeType,
  VoteType,
  stakeProposalThreshold,
  timeTravel,
} from "../utils/utils";

describe("Governance Flash Attack", async () => {
  const description = "gov proposal one";

  const setupTests = createFixture(["governance-tests"], async ({ get }) => {
    const { ethers } = await network.getOrCreate();
    const [user1, user2, user3] = await getFixedGasSigners();
    const staking = await ethers.getContractAt(
      "Staking",
      (await get("StakingProxy")).address,
    );
    const governanceFactory = await ethers.getContractAt(
      "RigoblockGovernanceFactory",
      (await get("RigoblockGovernanceFactory")).address,
    );
    const implementation = (await get("RigoblockGovernance")).address;
    const strategy = (await get("RigoblockGovernanceStrategy")).address;
    const governance = await governanceFactory.createGovernance.staticCall(
      implementation,
      strategy,
      parseEther("100000"), // 100k GRG
      parseEther("400000"), // 400K GRG
      TimeType.Timestamp,
      "Rigoblock Governance",
    );
    await governanceFactory.createGovernance(
      implementation,
      strategy,
      parseEther("100000"), // 100k GRG
      parseEther("400000"), // 400K GRG
      TimeType.Timestamp,
      "Rigoblock Governance",
    );
    const governanceInstance = await ethers.getContractAt(
      "RigoblockGovernance",
      governance,
    );
    const mockPool = await ethers.deployContract("MockOwned");
    const authority = await ethers.getContractAt(
      "Authority",
      (await get("Authority")).address,
    );
    await authority.setFactory(user1.address, true);
    const registry = await ethers.getContractAt(
      "PoolRegistry",
      (await get("PoolRegistry")).address,
    );
    const poolAddress = await mockPool.getAddress();
    const poolId = encodeBytes32String("mock");
    await registry.register(poolAddress, "mock pool", "MOCK", poolId);
    const grgToken = await ethers.getContractAt(
      "RigoToken",
      (await get("RigoToken")).address,
    );
    return {
      staking,
      governanceInstance,
      grgToken,
      grgTransferProxyAddress: (await get("ERC20Proxy")).address,
      poolId,
      poolAddress,
      strategy,
      user1,
      user2,
      user3,
    };
  });

  // a flash attack would still require staking proposal GRG (100k) but would allow upgrading i.e. staking implementation
  //  in order to unstake before staking epoch ends.
  describe("simulate flash attack", async () => {
    it("should not be able to execute during voting period", async () => {
      const {
        governanceInstance,
        grgToken,
        grgTransferProxyAddress,
        poolAddress,
        poolId,
        staking,
        user2,
      } = await setupTests();
      // we stake the minimum amount to make a proposal
      let amount = parseEther("100000");
      // stake 100k GRG from user1
      await stakeProposalThreshold({
        amount,
        grgToken,
        grgTransferProxyAddress,
        staking,
        poolAddress,
        poolId,
      });
      const data = grgToken.interface.encodeFunctionData(
        "approve(address,uint256)",
        [user2.address, amount],
      );
      const action = new ProposedAction(await grgToken.getAddress(), data, 0n);
      // a finished staking epoch is rolled forward when the proposal is created, so voting
      // starts at the new epoch's boundary: move past it to reach the voting window
      await timeTravel({ days: 14, mine: true });
      await governanceInstance.propose([action], description);
      await timeTravel({ days: 14, seconds: 2, mine: true });
      // after the end of the epoch, we  flash borrow and stake GRG in order to gain quorum and > 2/3 of all stake
      amount = parseEther("400000");
      await grgToken.transfer(user2.address, amount);
      await connect(grgToken, user2).approve(grgTransferProxyAddress, amount);
      await connect(staking, user2).stake(amount);
      const fromInfo = new StakeInfo(StakeStatus.Undelegated, poolId);
      const toInfo = new StakeInfo(StakeStatus.Delegated, poolId);
      await connect(staking, user2).moveStake(fromInfo, toInfo, amount);
      await staking.endEpoch();
      // voting is active since it has just started
      await connect(governanceInstance, user2).castVote(1, VoteType.For);
      // voting is closed as we have reached qualified consensus (proposal cannot fail under any circumstance)
      await expect(
        connect(governanceInstance, user2).castVote(1, VoteType.For),
      ).to.be.revertedWithCustomError(
        governanceInstance,
        "GovernorUnexpectedProposalState",
      );
      // transaction will be executed as it is in a new block. We keep this test as we want to catch an error should
      //  future upgrades modify this logic. Relevant as moving the voting end 1 block forward instead of same block
      //  as qualifying vote would create an attack vector with limited impact where voters keep postponing voting end.
      await expect(connect(governanceInstance, user2).execute(1)).to.emit(
        grgToken,
        "Approval",
      );
    });
  });

  describe("flash attack", async () => {
    it("should not be able to execute during voting period", async () => {
      const {
        governanceInstance,
        grgToken,
        grgTransferProxyAddress,
        poolAddress,
        poolId,
        staking,
        user2,
      } = await setupTests();
      const { ethers } = await network.getOrCreate();
      // we stake the minimum amount to make a proposal
      let amount = parseEther("100000");
      // stake 100k GRG from user1
      await stakeProposalThreshold({
        amount,
        grgToken,
        grgTransferProxyAddress,
        staking,
        poolAddress,
        poolId,
      });
      const data = grgToken.interface.encodeFunctionData(
        "approve(address,uint256)",
        [user2.address, amount],
      );
      const action = new ProposedAction(await grgToken.getAddress(), data, 0n);
      // a finished staking epoch is rolled forward when the proposal is created, so voting
      // starts at the new epoch's boundary: move past it to reach the voting window
      await timeTravel({ days: 14, mine: true });
      await governanceInstance.propose([action], description);
      await timeTravel({ days: 14, seconds: 2, mine: true });
      // after the end of the epoch, we  flash borrow and stake GRG in order to gain quorum and > 2/3 of all stake
      amount = parseEther("400000");
      const flashGovernance = await ethers.deployContract("FlashGovernance", [
        await staking.getAddress(),
        await governanceInstance.getAddress(),
        grgTransferProxyAddress,
      ]);
      // we allow the flash governance to move GRG
      await grgToken.approve(await flashGovernance.getAddress(), amount);
      await expect(flashGovernance.flashAttack(poolId, amount))
        .to.emit(governanceInstance, "VoteCast(address,uint256,uint8,uint256)")
        .withArgs(await flashGovernance.getAddress(), 1, VoteType.For, amount)
        // governance reverts with custom errors, which are emitted as raw return data
        .to.emit(flashGovernance, "ReturnDataEvent")
        .to.emit(flashGovernance, "ReturnDataEvent")
        .to.emit(flashGovernance, "CatchStringEvent")
        .withArgs("MOVE_STAKE_AMOUNT_HIGHER_THAN_WITHDRAWABLE_ERROR")
        // will revert without reason in old ERC20
        .to.emit(flashGovernance, "ReturnDataEvent")
        .withArgs("0x");
      // during the next block, transaction will be executed
      await expect(connect(governanceInstance, user2).execute(1)).to.emit(
        grgToken,
        "Approval",
      );
    });

    it("should not be able to execute via the OZ hash path during voting period", async () => {
      const {
        governanceInstance,
        grgToken,
        grgTransferProxyAddress,
        poolAddress,
        poolId,
        staking,
        user2,
      } = await setupTests();
      const { ethers } = await network.getOrCreate();
      // we stake the minimum amount to make a proposal
      let amount = parseEther("100000");
      // stake 100k GRG from user1
      await stakeProposalThreshold({
        amount,
        grgToken,
        grgTransferProxyAddress,
        staking,
        poolAddress,
        poolId,
      });
      const data = grgToken.interface.encodeFunctionData(
        "approve(address,uint256)",
        [user2.address, amount],
      );
      const action = new ProposedAction(await grgToken.getAddress(), data, 0n);
      // a finished staking epoch is rolled forward when the proposal is created, so voting
      // starts at the new epoch's boundary: move past it to reach the voting window
      await timeTravel({ days: 14, mine: true });
      await governanceInstance.propose([action], description);
      await timeTravel({ days: 14, seconds: 2, mine: true });
      // after the end of the epoch, we  flash borrow and stake GRG in order to gain quorum and > 2/3 of all stake
      amount = parseEther("400000");
      const flashGovernance = await ethers.deployContract("FlashGovernance", [
        await staking.getAddress(),
        await governanceInstance.getAddress(),
        grgTransferProxyAddress,
      ]);
      // we allow the flash governance to move GRG
      await grgToken.approve(await flashGovernance.getAddress(), amount);
      const targets = [await grgToken.getAddress()];
      const values = [0n];
      const calldatas = [data];
      const descriptionHash = keccak256(toUtf8Bytes(description));
      // the OZ execute resolves the proposal hash to id 1, then hits the same same-tx
      //  execution safeguard as execute(uint256): GovVotingClosed(1, Qualified)
      const govVotingClosed = governanceInstance.interface.getError(
        "GovVotingClosed(uint256,uint8)",
      )!;
      const expectedRevertData =
        govVotingClosed.selector +
        ethers.AbiCoder.defaultAbiCoder()
          .encode(["uint256", "uint8"], [1n, 3n])
          .slice(2);
      await expect(
        flashGovernance.flashAttackWithOzExecute(
          poolId,
          amount,
          targets,
          values,
          calldatas,
          descriptionHash,
        ),
      )
        .to.emit(governanceInstance, "VoteCast(address,uint256,uint8,uint256)")
        .withArgs(await flashGovernance.getAddress(), 1, VoteType.For, amount)
        // governance reverts with custom errors, which are emitted as raw return data
        .to.emit(flashGovernance, "ReturnDataEvent")
        // the OZ hash-based execute reverts with the governance state error
        .to.emit(flashGovernance, "ReturnDataEvent")
        .withArgs(expectedRevertData)
        // plain execute(uint256) reverts with the same state error
        .to.emit(flashGovernance, "ReturnDataEvent")
        .withArgs(expectedRevertData)
        .to.emit(flashGovernance, "CatchStringEvent")
        .withArgs("MOVE_STAKE_AMOUNT_HIGHER_THAN_WITHDRAWABLE_ERROR")
        // will revert without reason in old ERC20
        .to.emit(flashGovernance, "ReturnDataEvent")
        .withArgs("0x");
      // during the next block, transaction will be executed
      await expect(connect(governanceInstance, user2).execute(1)).to.emit(
        grgToken,
        "Approval",
      );
    });

    it("should reject a first voter whose stake exits in the vote-triggered epoch roll", async () => {
      const {
        governanceInstance,
        grgToken,
        grgTransferProxyAddress,
        poolAddress,
        poolId,
        staking,
        user2,
        user3,
      } = await setupTests();
      await stakeProposalThreshold({
        amount: parseEther("100000"),
        grgToken,
        grgTransferProxyAddress,
        staking,
        poolAddress,
        poolId,
      });

      const voterStake = parseEther("410000");
      const otherStake = parseEther("490000");
      await grgToken.transfer(user2.address, voterStake);
      await grgToken.transfer(user3.address, otherStake);
      for (const [signer, amount] of [
        [user2, voterStake],
        [user3, otherStake],
      ] as const) {
        await connect(grgToken, signer).approve(
          grgTransferProxyAddress,
          amount,
        );
        await connect(staking, signer).stake(amount);
        await connect(staking, signer).moveStake(
          new StakeInfo(StakeStatus.Undelegated, poolId),
          new StakeInfo(StakeStatus.Delegated, poolId),
          amount,
        );
      }
      await timeTravel({ days: 14, mine: true });
      await staking.endEpoch();

      const data = grgToken.interface.encodeFunctionData(
        "approve(address,uint256)",
        [user3.address, 1n],
      );
      const action = new ProposedAction(await grgToken.getAddress(), data, 0n);
      await connect(governanceInstance, user2).propose([action], description);
      await connect(staking, user2).moveStake(
        new StakeInfo(StakeStatus.Delegated, poolId),
        new StakeInfo(StakeStatus.Undelegated, poolId),
        voterStake,
      );
      await timeTravel({ days: 14, seconds: 2, mine: true });

      await expect(
        connect(governanceInstance, user2).castVote(1, VoteType.For),
      ).to.be.revertedWithCustomError(governanceInstance, "GovNoVotes");
      expect(
        (await governanceInstance.getProposalById(1)).proposal.votesFor,
      ).to.eq(0n);

      await staking.endEpoch();
      expect(await governanceInstance.getVotingPower(user2.address)).to.eq(0n);
      await connect(governanceInstance, user3).castVote(1, VoteType.Against);
      expect(
        (await governanceInstance.getProposalById(1)).proposal.votesAgainst,
      ).to.eq(otherStake);
    });
  });
});
