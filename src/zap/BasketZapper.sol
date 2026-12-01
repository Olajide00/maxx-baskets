// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IBasketView} from "../policy/IPolicy.sol";
import {IPriceOracle} from "../oracle/IPriceOracle.sol";
import {IStockSwapRouter} from "../router/IStockSwapRouter.sol";

/// @title BasketZapper — trade any token against a whole stock basket, in ONE
///        click, always at NAV, with zero inventory and zero AMM.
/// @notice An ETF used to need a market maker before you could trade it. This
///         contract is the primary market dressed up as a trading venue:
///         * `zapIn`  : any ERC-20 -> swap to USDC -> mint basket shares at
///           NAV (the vault's fee, pause, cap and staleness rails apply).
///         * `zapOut`: burn shares -> receive the pro-rata leg slices -> sell
///           every leg into USDC -> optionally swap into any output token.
///         The result behaves like a perpetual NAV-priced market for the
///         basket share, even though no pool of basket shares exists.
/// @dev Rails: oracle-derived `amountOutMin` on every swap, a router-vs-oracle
///      deviation breaker (same design as BasketRebalancer) so users are never
///      matched against a stale feed, and an optional zap fee (default 0).
contract BasketZapper is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    IStockSwapRouter public immutable router;
    IPriceOracle public immutable oracle;

    uint256 public slippageBps;
    /// @notice Max oracle-vs-router disagreement tolerated per swap (bps).
    uint256 public maxDeviationBps;
    /// @notice Optional fee on the final zap output (bps, 0 by default).
    uint256 public zapFeeBps;
    address public feeRecipient;
    uint256 public deadlineOffset;
    /// @dev Aerodrome factory to embed in routes (address(0) for the mock).
    address public routeFactory;

    event ZappedIn(
        address indexed vault, address indexed user, address indexed tokenIn, uint256 amountIn, uint256 shares
    );
    event ZappedOut(
        address indexed vault, address indexed user, address indexed tokenOut, uint256 shares, uint256 amountOut
    );
    event ParamsSet(uint256 slippageBps, uint256 maxDeviationBps, uint256 zapFeeBps, address feeRecipient);
    event RouteFactorySet(address factory);

    error ZeroAddress();
    error TooBig();
    error StalePrice(address token, uint256 ageSeconds, uint256 maxAgeSeconds);
    error DeviationTooWide(address token, uint256 impliedUsd8, uint256 oracleUsd8, uint256 maxDeviationBps);
    error SlippageExceeded(uint256 out, uint256 minOut);
    error ZeroAmount();

    constructor(
        address router_,
        address oracle_,
        address owner_,
        uint256 slippageBps_,
        uint256 maxDeviationBps_
    ) Ownable(owner_) {
        if (router_ == address(0) || oracle_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        router = IStockSwapRouter(router_);
        oracle = IPriceOracle(oracle_);
        _setParams(slippageBps_, maxDeviationBps_, 0, owner_);
        deadlineOffset = 300;
    }

    function setParams(uint256 slippageBps_, uint256 maxDeviationBps_, uint256 zapFeeBps_, address feeRecipient_)
        external
        onlyOwner
    {
        _setParams(slippageBps_, maxDeviationBps_, zapFeeBps_, feeRecipient_);
        emit ParamsSet(slippageBps_, maxDeviationBps_, zapFeeBps_, feeRecipient_);
    }

    function setRouteFactory(address factory) external onlyOwner {
        routeFactory = factory;
        emit RouteFactorySet(factory);
    }

    function _setParams(uint256 slippageBps_, uint256 maxDeviationBps_, uint256 zapFeeBps_, address feeRecipient_)
        internal
    {
        if (slippageBps_ > 1_000 || maxDeviationBps_ > 2_000 || zapFeeBps_ > 100) revert TooBig();
        slippageBps = slippageBps_;
        maxDeviationBps = maxDeviationBps_;
        zapFeeBps = zapFeeBps_;
        feeRecipient = feeRecipient_;
    }

    // --------------------------------------------------------------- users

    /// @notice Buy basket shares with ANY token: swap to USDC if needed, then
    ///         mint at NAV through the vault's guarded USDC path.
    /// @param vault         BasketVault address.
    /// @param tokenIn       Input token (USDC skips the swap).
    /// @param amountIn      Input amount.
    /// @param minSharesOut  Revert if fewer shares would be minted.
    function zapIn(address vault, address tokenIn, uint256 amountIn, uint256 minSharesOut)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (amountIn == 0) revert ZeroAmount();
        IBasketView v = IBasketView(vault);
        address usdc = address(v.usdc());

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 usdcIn = amountIn;

        if (tokenIn != usdc) {
            IStockSwapRouter.Route[] memory routes = new IStockSwapRouter.Route[](1);
            routes[0] = IStockSwapRouter.Route({from: tokenIn, to: usdc, stable: false, factory: routeFactory});
            uint256 expected6 = _usd6Value(tokenIn, amountIn, vault);
            uint256 minOut = Math.mulDiv(expected6, 10_000 - slippageBps, 10_000);
            _checkDeviation(tokenIn, usdc, usdc, routes);
            IERC20(tokenIn).forceApprove(address(router), amountIn);
            uint256[] memory amounts = router.swapExactTokensForTokens(
                amountIn, minOut, routes, address(this), block.timestamp + deadlineOffset
            );
            usdcIn = amounts[1];
        }

        IERC20(usdc).forceApprove(vault, usdcIn);
        shares = IVaultDeposit(vault).deposit(usdcIn, minSharesOut);
        // The vault minted to the zapper; hand the shares to the user.
        IERC20(vault).safeTransfer(msg.sender, shares);

        // Return any dust left by rounding.
        uint256 dust = IERC20(usdc).balanceOf(address(this));
        if (dust > 0) IERC20(usdc).safeTransfer(msg.sender, dust);

        emit ZappedIn(vault, msg.sender, tokenIn, amountIn, shares);
    }

    /// @notice Sell basket shares for ANY token: burn at NAV, sell every leg
    ///         slice into USDC, then swap into `tokenOut` (USDC skips it).
    /// @param vault        BasketVault address.
    /// @param shares       Shares to sell.
    /// @param tokenOut     Output token.
    /// @param minTokenOut  Revert if the output is below this.
    function zapOut(address vault, uint256 shares, address tokenOut, uint256 minTokenOut)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        if (shares == 0) revert ZeroAmount();
        IBasketView v = IBasketView(vault);
        address usdc = address(v.usdc());

        IERC20(vault).safeTransferFrom(msg.sender, address(this), shares);
        (uint256 usdcOut, uint256[] memory legAmounts) = IVaultRedeem(vault).redeem(shares);
        (address[] memory toks,) = v.getBasket();

        // Sell every leg slice into USDC, guarded per leg.
        uint256 totalUsd6 = _sellLegsToUsdc(vault, usdc, toks, legAmounts);
        totalUsd6 += usdcOut;

        if (tokenOut != usdc) {
            amountOut = _swapUsdcTo(vault, usdc, tokenOut, totalUsd6);
        } else {
            amountOut = totalUsd6;
        }

        // Optional zap fee, taken from the output.
        uint256 fee = Math.mulDiv(amountOut, zapFeeBps, 10_000);
        if (fee > 0) IERC20(tokenOut).safeTransfer(feeRecipient, fee);
        amountOut -= fee;

        if (amountOut < minTokenOut) revert SlippageExceeded(amountOut, minTokenOut);
        IERC20(tokenOut).safeTransfer(msg.sender, amountOut);

        emit ZappedOut(vault, msg.sender, tokenOut, shares, amountOut);
    }

    // ----------------------------------------------------------- internals

    /// @dev Sell each redeemed leg slice into USDC (deviation breaker + oracle
    ///      minOut per leg). Returns the USDC proceeds of the LEG sales only.
    function _sellLegsToUsdc(
        address vault,
        address usdc,
        address[] memory toks,
        uint256[] memory legAmounts
    ) internal returns (uint256 proceeds6) {
        IStockSwapRouter.Route[] memory routes = new IStockSwapRouter.Route[](1);
        for (uint256 i = 0; i < toks.length; ++i) {
            uint256 amt = legAmounts[i];
            if (amt == 0) continue;
            routes[0] = IStockSwapRouter.Route({from: toks[i], to: usdc, stable: false, factory: routeFactory});
            uint256 expected6 = _usd6Value(toks[i], amt, vault);
            uint256 minOut = Math.mulDiv(expected6, 10_000 - slippageBps, 10_000);
            _checkDeviation(toks[i], usdc, usdc, routes);
            IERC20(toks[i]).forceApprove(address(router), amt);
            uint256[] memory amounts = router.swapExactTokensForTokens(
                amt, minOut, routes, address(this), block.timestamp + deadlineOffset
            );
            proceeds6 += amounts[1];
        }
    }

    /// @dev Swap the accumulated USDC into `tokenOut` with an oracle minOut.
    function _swapUsdcTo(address vault, address usdc, address tokenOut, uint256 usdcIn)
        internal
        returns (uint256 amountOut)
    {
        IStockSwapRouter.Route[] memory routes = new IStockSwapRouter.Route[](1);
        routes[0] = IStockSwapRouter.Route({from: usdc, to: tokenOut, stable: false, factory: routeFactory});
        uint256 dOut = IERC20Metadata(tokenOut).decimals();
        (uint256 price8,) = _requireFreshPrice(tokenOut, vault);
        uint256 expected = Math.mulDiv(usdcIn, 10 ** (dOut + 2), price8);
        uint256 minOut = Math.mulDiv(expected, 10_000 - slippageBps, 10_000);
        _checkDeviation(usdc, tokenOut, usdc, routes);
        IERC20(usdc).forceApprove(address(router), usdcIn);
        uint256[] memory amounts = router.swapExactTokensForTokens(
            usdcIn, minOut, routes, address(this), block.timestamp + deadlineOffset
        );
        amountOut = amounts[1];
    }

    /// @dev USD value (6 dec) of `amount` of `token` at the oracle, with the
    ///      vault's staleness bound applied.
    function _usd6Value(address token, uint256 amount, address vault) internal view returns (uint256) {
        (uint256 price8,) = _requireFreshPrice(token, vault);
        uint256 d = IERC20Metadata(token).decimals();
        return Math.mulDiv(amount, price8, 10 ** (d + 2));
    }

    function _requireFreshPrice(address token, address vault)
        internal
        view
        returns (uint256 price8, uint256 updatedAt)
    {
        (price8, updatedAt) = oracle.getPriceData(token);
        uint256 maxAge = IBasketView(vault).maxPriceAge();
        if (maxAge != 0 && block.timestamp > updatedAt && block.timestamp - updatedAt > maxAge) {
            revert StalePrice(token, block.timestamp - updatedAt, maxAge);
        }
    }

    /// @dev Circuit breaker: the router's live implied price of the STOCK side
    ///      of the route must sit within `maxDeviationBps` of the oracle,
    ///      otherwise the user would be matched against a possibly-stale feed.
    ///      Works both ways: selling stock->USDC and buying USDC->stock.
    function _checkDeviation(address from, address to, address usdc, IStockSwapRouter.Route[] memory routes)
        internal
        view
    {
        address stock;
        uint256 impliedUsd8;

        if (to == usdc) {
            // Selling `from` (the stock) for USDC: quote 0.01 token -> USDC-6.
            // out6 = price6 / 100, so price8 = price6 * 100 = out6 * 10_000.
            stock = from;
            uint256 probe = 10 ** (IERC20Metadata(stock).decimals() - 2); // 0.01 token
            uint256[] memory amounts = router.getAmountsOut(probe, routes);
            impliedUsd8 = amounts[1] * 10_000;
        } else {
            // Buying `to` (the stock) with USDC: quote $1 -> token units.
            stock = to;
            uint256[] memory amounts = router.getAmountsOut(1e6, routes);
            uint256 got = amounts[1];
            impliedUsd8 = got == 0 ? 0 : Math.mulDiv(1e14, 1, got); // 1e6 * 1e8 / got
        }

        (uint256 oracleUsd8,) = oracle.getPriceData(stock);
        uint256 diff = impliedUsd8 > oracleUsd8 ? impliedUsd8 - oracleUsd8 : oracleUsd8 - impliedUsd8;
        if (diff > Math.mulDiv(oracleUsd8, maxDeviationBps, 10_000)) {
            revert DeviationTooWide(stock, impliedUsd8, oracleUsd8, maxDeviationBps);
        }
    }
}

/// @dev Narrow handle on BasketVault's guarded USDC entry.
interface IVaultDeposit {
    function deposit(uint256 usdcIn, uint256 minSharesOut) external returns (uint256 shares);
}

/// @dev Narrow handle on BasketVault's pro-rata exit.
interface IVaultRedeem {
    function redeem(uint256 shares) external returns (uint256 usdcOut, uint256[] memory amounts);
}
