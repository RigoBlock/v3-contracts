// SPDX-License-Identifier: Apache-2.0-or-later
pragma solidity ^0.8.0;

import {ExchangeRouter} from "gmx-synthetics/router/ExchangeRouter.sol";

// Chain-specific GMX v2 constants shared across the protocol.
// Constants are declared at file level so consumers can import only the
// symbols they need and reference them without a library prefix.
uint256 constant ARBITRUM_CHAIN_ID = 42161;
address constant WRAPPED_NATIVE = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;

// GMX v2.2.1 router and Reader. The pinned 2026-10-23-deployments submodule supplies the matching
// addresses, ABI types, and contract interfaces.
ExchangeRouter constant GMX_ROUTER = ExchangeRouter(0x6776c2b52179BC737193DE3bc75262681006AA27);

address constant _GMX_READER = 0xAda708aFf0f1D784D28cd8Ff4d6D977fF9599e5D;
address constant _GMX_DATA_STORE = 0xFD70de6b91282D8017aA4E741e9Ae325CAb992d8;
address constant _GMX_ROLE_STORE = 0x3c3d99FD298f679DBC2CEcd132b4eC4d0F5e6e72;
address constant _GMX_REFERRAL_STORAGE = 0xe6fab3F0c7199b0d34d7FbE83394fc0e0D06e99d;
address constant _GMX_CHAINLINK_PRICE_FEED = 0x90218fbb064b1475E4382b041Cc7ccF08AF718B0;
uint256 constant _MAX_GMX_POSITIONS = 32;

// Role required by GMX contracts to mutate DataStore state. The ExchangeRouter
// must hold it for order writes and claims to succeed.
bytes32 constant _GMX_CONTROLLER_ROLE = keccak256(abi.encode("CONTROLLER"));

bytes32 constant _KEY_FEE_BASE = keccak256(abi.encode("ESTIMATED_GAS_FEE_BASE_AMOUNT_V2_1"));
bytes32 constant _KEY_FEE_PER_ORACLE = keccak256(abi.encode("ESTIMATED_GAS_FEE_PER_ORACLE_PRICE"));
bytes32 constant _POSITION_SIZE_IN_USD_KEY = keccak256(abi.encode("SIZE_IN_USD"));
bytes32 constant _KEY_FEE_MULTIPLIER = keccak256(abi.encode("ESTIMATED_GAS_FEE_MULTIPLIER_FACTOR"));
bytes32 constant _KEY_INCREASE_ORDER_GAS = keccak256(abi.encode("INCREASE_ORDER_GAS_LIMIT"));
bytes32 constant _KEY_DECREASE_ORDER_GAS = keccak256(abi.encode("DECREASE_ORDER_GAS_LIMIT"));
uint256 constant _FLOAT_PRECISION = 1e30;

uint256 constant _ORDER_ORACLE_PRICE_COUNT = 3;
