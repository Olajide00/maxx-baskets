// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Mock token for local and Base Sepolia demos.
/// @dev Mirrors the shape of real Base tokenized stocks: plain ERC-20, 6 decimals,
///      supply controlled by the issuer (owner). Used for both mock stocks (mAAPL ...)
///      and the mock USDC deposit token. NEVER deploy the faucet `mint` in production.
contract MockToken is ERC20, Ownable {
    uint8 private immutable _decimals;

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        address owner_
    ) ERC20(name_, symbol_) Ownable(owner_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    /// @dev Testnet-only faucet mint. Real tokenized stocks mint against custodied
    ///      shares of the underlying equity.
    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    /// @dev Testnet-only issuer burn, used by corporate-action demos (splits
    ///      adjust supply AND price together). Real issuers adjust balances the
    ///      same way when a split / reverse split / buyback executes.
    function burn(address from, uint256 amount) external onlyOwner {
        _burn(from, amount);
    }
}
