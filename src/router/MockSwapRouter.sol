// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IStockSwapRouter} from "./IStockSwapRouter.sol";

/// @notice Testnet swap router with an admin-set price book (testnet only).
/// @dev Implements `IStockSwapRouter` (Aerodrome-shaped) with a constant price
///      per token: swapping from -> to trades at price[from] / price[to]
///      (USD per whole token, 6 decimals), minus `feeBps`. There is no pool
///      depth, so swaps do not move the price — perfect for deterministic
///      rebalancing/zapping tests and the Base Sepolia demo. NEVER mainnet.
contract MockSwapRouter is IStockSwapRouter, Ownable {
    using SafeERC20 for IERC20;
    using Math for uint256;

    /// @notice Swap fee in bps (charged on the output). 0 by default so the
    ///         demo arithmetic stays 1:1 with the oracle prices.
    uint256 public feeBps;
    /// @notice USD price per whole token, 6 decimals.
    mapping(address token => uint256) public priceUsd6;
    /// @notice Gas-free way to make a swap fail mid-test (burns no funds: the
    ///         failure happens before any transfer in `swapExactTokensForTokens`).
    bool public swapsBlocked;

    event PriceSet(address indexed token, uint256 priceUsd6);
    event FeeSet(uint256 feeBps);
    event SwapsBlocked(bool blocked);
    event Swapped(address indexed from, address indexed to, uint256 amountIn, uint256 amountOut, address to_);

    error ZeroPrice();
    error PriceNotSet(address token);
    error SameToken();
    error Expired();
    error TooLittleReceived(uint256 amountOut, uint256 amountOutMin);
    error SwapsAreBlocked();

    constructor(address owner_) Ownable(owner_) {}

    function setPrice(address token, uint256 priceUsd6_) external onlyOwner {
        if (priceUsd6_ == 0) revert ZeroPrice();
        priceUsd6[token] = priceUsd6_;
        emit PriceSet(token, priceUsd6_);
    }

    function setFeeBps(uint256 feeBps_) external onlyOwner {
        feeBps = feeBps_;
        emit FeeSet(feeBps_);
    }

    function setSwapsBlocked(bool blocked) external onlyOwner {
        swapsBlocked = blocked;
        emit SwapsBlocked(blocked);
    }

    /// @inheritdoc IStockSwapRouter
    function getAmountsOut(uint256 amountIn, Route[] calldata routes)
        public
        view
        override
        returns (uint256[] memory amounts)
    {
        if (routes.length == 0) revert SameToken();
        amounts = new uint256[](routes.length + 1);
        amounts[0] = amountIn;
        for (uint256 i = 0; i < routes.length; ++i) {
            amounts[i + 1] = _quote(amounts[i], routes[i].from, routes[i].to);
        }
    }

    /// @inheritdoc IStockSwapRouter
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        Route[] calldata routes,
        address to,
        uint256 deadline
    ) external override returns (uint256[] memory amounts) {
        if (swapsBlocked) revert SwapsAreBlocked();
        if (block.timestamp > deadline) revert Expired();
        amounts = getAmountsOut(amountIn, routes);
        uint256 out = amounts[amounts.length - 1];
        if (out < amountOutMin) revert TooLittleReceived(out, amountOutMin);

        IERC20(routes[0].from).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(routes[routes.length - 1].to).safeTransfer(to, out);
        emit Swapped(routes[0].from, routes[routes.length - 1].to, amountIn, out, to);
    }

    /// @dev Constant-price conversion with decimals handling, minus the fee.
    function _quote(uint256 amountIn, address from, address to) internal view returns (uint256) {
        if (from == to) revert SameToken();
        uint256 pf = priceUsd6[from];
        uint256 pt = priceUsd6[to];
        if (pf == 0) revert PriceNotSet(from);
        if (pt == 0) revert PriceNotSet(to);
        uint256 df = IERC20Metadata(from).decimals();
        uint256 dt = IERC20Metadata(to).decimals();
        // Two mulDiv steps keep every intermediate well inside uint256.
        uint256 out = amountIn.mulDiv(pf, pt);
        out = out.mulDiv(10 ** dt, 10 ** df);
        return out.mulDiv(10_000 - feeBps, 10_000);
    }
}
