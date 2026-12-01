// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Read-only view of a BasketVault, so policy and strategy contracts
///         can work against any basket without importing the vault.
interface IBasketView {
    /// @notice Constituent addresses + static target weights (bps).
    function getBasket() external view returns (address[] memory tokens, uint256[] memory weightsBps);

    /// @notice Total value held: idle USDC + constituents at oracle prices (6 dec).
    function totalNavUsd6() external view returns (uint256);

    /// @notice NAV per whole share, 6 decimals ($1.000000 = 1_000_000).
    function navPerShareUsd6() external view returns (uint256);

    /// @notice The basket's USDC-shaped settlement token.
    function usdc() external view returns (IERC20);

    /// @notice Max accepted price age (0 = off).
    function maxPriceAge() external view returns (uint256);

    function owner() external view returns (address);
}

/// @notice An allocation policy: executable code that decides how a stock
///         basket is weighted. This is the "programmable" in Programmable
///         Stock Markets — instead of a static ETF prospectus, the target
///         weights are produced by an on-chain contract that anyone can write
///         and the basket owner can attach (via `BasketRebalancer.setPolicy`).
/// @dev Lifecycle: a keeper calls `observe(vault)` periodically (it records
///      price history for signal-based policies), then anyone can call
///      `BasketRebalancer.rebalance(vault)` which reads `targetWeightsBps`
///      and trades the basket toward the returned allocation.
interface IPolicy {
    /// @notice Target weights (bps) aligned with `IBasketView(vault).getBasket()`
    ///         tokens. MUST sum to exactly 10_000 (the rebalancer enforces it).
    function targetWeightsBps(address vault) external view returns (uint256[] memory weightsBps);

    /// @notice Record one price observation for every constituent (keeper-facing).
    function observe(address vault) external;
}
