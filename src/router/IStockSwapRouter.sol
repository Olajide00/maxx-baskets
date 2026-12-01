// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Swap router abstraction used by the rebalancer and the zapper.
/// @dev The interface is byte-compatible with Aerodrome's `IRouter` (the two
///      functions below match Aerodrome's signatures exactly, including the
///      `Route` struct), so on Base mainnet you point `BasketRebalancer` /
///      `BasketZapper` at the real Aerodrome router and pass the Aerodrome
///      factory address in every route. On Base Sepolia demos without pools
///      you deploy `MockSwapRouter` instead — the calling code is identical.
interface IStockSwapRouter {
    /// @dev Same shape as Aerodrome's `Route`. `stable` picks the stable vs
    ///      volatile pool; `factory` must be Aerodrome's factory on mainnet.
    struct Route {
        address from;
        address to;
        bool stable;
        address factory;
    }

    /// @notice Quote a multi-hop swap. `amounts[0] == amountIn`,
    ///         `amounts[length-1]` is the expected output.
    function getAmountsOut(uint256 amountIn, Route[] calldata routes)
        external
        view
        returns (uint256[] memory amounts);

    /// @notice Execute a swap. Pulls `amountIn` of `routes[0].from` from
    ///         `msg.sender` and sends the output to `to`. Returns the same
    ///         shape as `getAmountsOut`.
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        Route[] calldata routes,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}
