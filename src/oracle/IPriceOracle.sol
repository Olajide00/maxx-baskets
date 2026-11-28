// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Price source the BasketVault values constituents with.
/// @dev Prices are USD per WHOLE token, 8 decimals (Chainlink convention). For Base
///      tokenized stocks the price must already include the B20 multiplier (the
///      Coinbase feeds publish total-return values = underlying price x multiplier),
///      because the vault values RAW token balances. Do not apply the multiplier twice.
interface IPriceOracle {
    /// @notice Latest price only. Reverts if the token is unpriced.
    function getPriceUsd8(address token) external view returns (uint256);

    /// @notice Latest price and the unix time it was last updated by its source.
    ///         The vault uses `updatedAt` to refuse deposits against a dead feed.
    function getPriceData(address token) external view returns (uint256 priceUsd8, uint256 updatedAt);
}
