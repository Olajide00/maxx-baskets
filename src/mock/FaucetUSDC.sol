// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockToken} from "./MockToken.sol";

/// @notice 6-decimal mock USDC with a public faucet so anyone can try the vault on a
///         testnet. TESTNET ONLY: anyone can mint, so it has no value.
contract FaucetUSDC is MockToken {
    uint256 public constant FAUCET_AMOUNT = 10_000e6; // 10,000 mUSDC per call

    constructor(address owner_) MockToken("Mock USDC", "mUSDC", 6, owner_) {}

    /// @notice Mint 10,000 mUSDC to the caller.
    function faucet() external {
        _mint(msg.sender, FAUCET_AMOUNT);
    }
}
