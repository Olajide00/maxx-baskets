// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockToken} from "./MockToken.sol";

/// @notice MockToken with a transfer blocklist, to model a B20 transfer policy (or a
///         USDC-style blacklist) that makes transfers to/from an address revert.
///         Testnet / unit tests only.
contract MockBlocklistToken is MockToken {
    mapping(address account => bool) public blocked;

    error Blocked(address account);

    constructor(string memory name_, string memory symbol_, uint8 decimals_, address owner_)
        MockToken(name_, symbol_, decimals_, owner_)
    {}

    function setBlocked(address account, bool isBlocked) external onlyOwner {
        blocked[account] = isBlocked;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (blocked[from]) revert Blocked(from);
        if (blocked[to]) revert Blocked(to);
        super._update(from, to, value);
    }
}
