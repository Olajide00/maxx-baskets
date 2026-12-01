// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IBasketView, IPolicy} from "../policy/IPolicy.sol";
import {IPriceOracle} from "../oracle/IPriceOracle.sol";
import {IStockSwapRouter} from "../router/IStockSwapRouter.sol";

/// @dev Minimal handle on BasketVault's owner-only allowance lever so the
///      rebalancer can request its own trading permissions.
interface IVaultOwnerOps {
    function approveAsset(address token, address spender, uint256 amount) external;
}

/// @title BasketRebalancer — the engine that turns a static ETF into a live,
///        self-correcting, programmable stock market.
/// @notice Anyone (not just the owner) can call `rebalance`: the contract reads
///         the vault's attached `IPolicy`, measures each leg's drift against
///         the target allocation and trades the overweights into the
///         underweights through the swap router (Aerodrome-shaped), bounded by
///         per-swap caps so a call is a safe TWAP slice, not a shock trade.
/// @dev Safety rails, in the order they fire:
///      1. Policy targets must sum to exactly 10_000 bps (`BadWeightsSum`).
///      2. Oracle freshness: if the vault has `maxPriceAge` on, a stale feed
///         stops every trade (`StalePrice`).
///      3. Deviation circuit breaker: before each swap the router's implied
///         price is probed and compared to the oracle. If they disagree by
///         more than `maxDeviationBps` the trade is refused (`DeviationTooWide`)
///         — this is what closes the stale-oracle arbitrage window that the
///         M2 review flagged: a keeper cannot be tricked into selling inventory
///         below intrinsic value, and a user cannot lean on a dead feed.
///      4. Slippage: every swap gets an `amountOutMin` derived from the oracle
///         price minus `slippageBps`.
///      5. Size caps: `maxSwapUsd6` per swap and `minTradeUsd6` to avoid dust
///         trades, so permissionless rebalancing cannot grief the vault.
contract BasketRebalancer is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    IStockSwapRouter public immutable router;
    IPriceOracle public immutable oracle;

    /// @notice Max slippage per swap vs the oracle price (bps).
    uint256 public slippageBps;
    /// @notice Max oracle-vs-router disagreement tolerated before the breaker
    ///         trips (bps).
    uint256 public maxDeviationBps;
    /// @notice Max notional of ONE swap (USD, 6 decimals) — the TWAP slice size.
    uint256 public maxSwapUsd6;
    /// @notice Ignore drifts smaller than this notional (USD, 6 decimals).
    uint256 public minTradeUsd6;
    /// @notice Ignore weight drift smaller than this many bps.
    uint256 public driftToleranceBps;
    /// @notice Deadline slack appended to block.timestamp for swaps (seconds).
    uint256 public deadlineOffset;
    /// @dev Aerodrome factory to embed in routes (address(0) for the mock).
    address public routeFactory;

    mapping(address vault => IPolicy) public policies;

    event PolicySet(address indexed vault, address policy);
    event ParamsSet(
        uint256 slippageBps,
        uint256 maxDeviationBps,
        uint256 maxSwapUsd6,
        uint256 minTradeUsd6,
        uint256 driftToleranceBps
    );
    event RouteFactorySet(address factory);
    event LegSold(address indexed vault, address indexed token, uint256 amountIn, uint256 usdcOut);
    event LegBought(address indexed vault, address indexed token, uint256 usdcIn, uint256 amountOut);
    event Rebalanced(address indexed vault, address indexed caller, uint256 soldUsd6, uint256 boughtUsd6);
    event CashDeployed(address indexed vault, address indexed caller, uint256 spentUsd6);

    error NoPolicy(address vault);
    error BadWeightsSum(uint256 sum);
    error LengthMismatch();
    error StalePrice(address token, uint256 ageSeconds, uint256 maxAgeSeconds);
    error DeviationTooWide(address token, uint256 impliedUsd8, uint256 oracleUsd8, uint256 maxDeviationBps);
    error SlippageExceeded(uint256 quotedOut, uint256 minOut);
    error NeedsAllowance(address token, address vault);
    error TooBig();
    error NothingToDeploy();
    error ZeroAddress();

    constructor(
        address router_,
        address oracle_,
        address owner_,
        uint256 slippageBps_,
        uint256 maxDeviationBps_,
        uint256 maxSwapUsd6_
    ) Ownable(owner_) {
        if (router_ == address(0) || oracle_ == address(0)) revert ZeroAddress();
        router = IStockSwapRouter(router_);
        oracle = IPriceOracle(oracle_);
        _setParams(slippageBps_, maxDeviationBps_, maxSwapUsd6_, 50e6, 100, 300);
    }

    // -------------------------------------------------------------- owner

    /// @notice Attach an allocation policy to a vault. The policy's current
    ///         target is validated (length + sum) at attach time.
    function setPolicy(address vault, IPolicy policy) external onlyOwner {
        if (vault == address(0) || address(policy) == address(0)) revert ZeroAddress();
        (address[] memory toks,) = IBasketView(vault).getBasket();
        uint256[] memory targets = policy.targetWeightsBps(vault);
        _checkTargets(targets, toks.length);
        policies[vault] = policy;
        emit PolicySet(vault, address(policy));
    }

    /// @notice Convenience read: which assets the rebalancer needs an owner
    ///         grant for (idle USDC + every leg). The VAULT OWNER must call
    ///         `vault.approveAsset(token, address(this), type(uint256).max)`
    ///         for each — trades themselves stay guarded by the caps above.
    function assetsNeedingAllowance(address vault) external view returns (address[] memory assets) {
        IBasketView v = IBasketView(vault);
        (address[] memory toks,) = v.getBasket();
        assets = new address[](toks.length + 1);
        assets[0] = address(v.usdc());
        for (uint256 i = 0; i < toks.length; ++i) assets[i + 1] = toks[i];
    }

    function setParams(
        uint256 slippageBps_,
        uint256 maxDeviationBps_,
        uint256 maxSwapUsd6_,
        uint256 minTradeUsd6_,
        uint256 driftToleranceBps_,
        uint256 deadlineOffset_
    ) external onlyOwner {
        _setParams(
            slippageBps_, maxDeviationBps_, maxSwapUsd6_, minTradeUsd6_, driftToleranceBps_, deadlineOffset_
        );
    }

    function setRouteFactory(address factory) external onlyOwner {
        routeFactory = factory;
        emit RouteFactorySet(factory);
    }

    function _setParams(
        uint256 slippageBps_,
        uint256 maxDeviationBps_,
        uint256 maxSwapUsd6_,
        uint256 minTradeUsd6_,
        uint256 driftToleranceBps_,
        uint256 deadlineOffset_
    ) internal {
        if (slippageBps_ > 1_000 || maxDeviationBps_ > 2_000) revert TooBig();
        slippageBps = slippageBps_;
        maxDeviationBps = maxDeviationBps_;
        maxSwapUsd6 = maxSwapUsd6_;
        minTradeUsd6 = minTradeUsd6_;
        driftToleranceBps = driftToleranceBps_;
        deadlineOffset = deadlineOffset_;
        emit ParamsSet(slippageBps_, maxDeviationBps_, maxSwapUsd6_, minTradeUsd6_, driftToleranceBps_);
    }

    // ------------------------------------------------------------- keepers

    /// @notice Read the policy, measure the drift, trade the basket back to
    ///         target. Permissionless and capped: a hostile "keeper" can at
    ///         worst help the basket (any trade must IMPROVE drift) and can
    ///         never move more than `maxSwapUsd6` per leg per call.
    function rebalance(address vault) external nonReentrant returns (uint256 soldUsd6, uint256 boughtUsd6) {
        IPolicy policy = policies[vault];
        if (address(policy) == address(0)) revert NoPolicy(vault);

        IBasketView v = IBasketView(vault);
        (address[] memory toks,) = v.getBasket();
        uint256[] memory targets = policy.targetWeightsBps(vault);
        _checkTargets(targets, toks.length);

        uint256 nav6 = v.totalNavUsd6();
        uint256[] memory currentBps = _currentWeights(vault, toks);
        uint256 remainingIdle = IERC20(v.usdc()).balanceOf(vault);

        for (uint256 i = 0; i < toks.length; ++i) {
            int256 drift = int256(currentBps[i]) - int256(targets[i]);
            uint256 sold;
            uint256 bought;
            (remainingIdle, sold, bought) = _tradeLeg(vault, toks[i], drift, nav6, remainingIdle);
            soldUsd6 += sold;
            boughtUsd6 += bought;
        }

        emit Rebalanced(vault, msg.sender, soldUsd6, boughtUsd6);
    }

    /// @dev Trades ONE leg back toward its policy target, bounded by the
    ///      caps. Returns the updated idle-USDC budget and the USD notionals.
    function _tradeLeg(address vault, address token, int256 drift, uint256 nav6, uint256 remainingIdle)
        internal
        returns (uint256 idle, uint256 soldUsd6, uint256 boughtUsd6)
    {
        idle = remainingIdle;
        IBasketView v = IBasketView(vault);
        address usdc = address(v.usdc());

        if (drift > int256(driftToleranceBps)) {
            // Overweight: sell the excess into USDC.
            uint256 valueUsd6 = Math.mulDiv(nav6, uint256(drift), 10_000);
            if (valueUsd6 > maxSwapUsd6) valueUsd6 = maxSwapUsd6;
            if (valueUsd6 < minTradeUsd6) return (idle, 0, 0);
            (uint256 price8,) = _requireFreshPrice(token, vault);
            uint256 amountIn = _usd6ToTokens(valueUsd6, price8, token);
            if (amountIn == 0) return (idle, 0, 0);
            // Budget with the ACTUAL proceeds, not the intended notional:
            // rounding dust matters when the buy leg reuses the same cash.
            uint256 got = _swapFromVault(vault, token, usdc, amountIn, true);
            idle += got;
            soldUsd6 = got;
        } else if (-drift > int256(driftToleranceBps)) {
            // Underweight: buy the deficit with the vault's idle USDC.
            uint256 needUsd6 = Math.mulDiv(nav6, uint256(-drift), 10_000);
            if (needUsd6 > maxSwapUsd6) needUsd6 = maxSwapUsd6;
            if (needUsd6 < minTradeUsd6) return (idle, 0, 0);
            if (needUsd6 > idle) needUsd6 = idle;
            if (needUsd6 < minTradeUsd6) return (idle, 0, 0);
            _buyLeg(vault, token, usdc, needUsd6);
            idle -= needUsd6;
            boughtUsd6 = needUsd6;
        }
    }

    /// @notice Invest up to `cashUsd6` of the vault's idle USDC into the legs
    ///         the policy is most underweight in — on-chain dividend
    ///         reinvestment (DRIP) and cash-deployment in one call.
    ///         Permissionless: trades are capped and must close shortfall.
    function deployCash(address vault, uint256 cashUsd6)
        external
        nonReentrant
        returns (uint256 spentUsd6)
    {
        IPolicy policy = policies[vault];
        if (address(policy) == address(0)) revert NoPolicy(vault);

        IBasketView v = IBasketView(vault);
        (address[] memory toks,) = v.getBasket();
        uint256[] memory targets = policy.targetWeightsBps(vault);
        _checkTargets(targets, toks.length);

        uint256[] memory currentBps = _currentWeights(vault, toks);
        uint256[] memory shortfall = new uint256[](toks.length);
        uint256 totalShortfall;
        for (uint256 i = 0; i < toks.length; ++i) {
            shortfall[i] = targets[i] > currentBps[i] ? targets[i] - currentBps[i] : 0;
            totalShortfall += shortfall[i];
        }

        uint256 cash = IERC20(v.usdc()).balanceOf(vault);
        if (cashUsd6 < cash) cash = cashUsd6;
        if (cash == 0) revert NothingToDeploy();

        for (uint256 i = 0; i < toks.length; ++i) {
            if (shortfall[i] == 0) continue;
            uint256 spend = Math.mulDiv(cash, shortfall[i], totalShortfall);
            if (spend > maxSwapUsd6) spend = maxSwapUsd6;
            if (spend < minTradeUsd6) continue;
            _buyLeg(vault, toks[i], address(v.usdc()), spend);
            spentUsd6 += spend;
        }

        emit CashDeployed(vault, msg.sender, spentUsd6);
    }

    // ----------------------------------------------------------- internals

    /// @dev Buy `usdcIn` worth of `token` with the vault's idle USDC and emit
    ///      the leg event. Shared by `rebalance` and `deployCash`.
    function _buyLeg(address vault, address token, address usdc, uint256 usdcIn) internal {
        uint256 before = IERC20(token).balanceOf(vault);
        _swapFromVault(vault, usdc, token, usdcIn, true);
        emit LegBought(vault, token, usdcIn, IERC20(token).balanceOf(vault) - before);
    }

    function _checkTargets(uint256[] memory targets, uint256 expectedLen) internal pure {
        if (targets.length != expectedLen) revert LengthMismatch();
        uint256 sum;
        for (uint256 i = 0; i < targets.length; ++i) sum += targets[i];
        if (sum != 10_000) revert BadWeightsSum(sum);
    }

    /// @dev Current weights over the LEGS only (idle USDC excluded), bps,
    ///      aligned with `toks`. A vault holding nothing but USDC gives all
    ///      zeros — `deployCash` treats that as maximum shortfall.
    function _currentWeights(address vault, address[] memory toks)
        internal
        view
        returns (uint256[] memory wBps)
    {
        uint256 n = toks.length;
        uint256[] memory value6 = new uint256[](n);
        uint256 total;
        for (uint256 i = 0; i < n; ++i) {
            (uint256 price8,) = oracle.getPriceData(toks[i]);
            uint256 bal = IERC20(toks[i]).balanceOf(vault);
            uint256 d = IERC20Metadata(toks[i]).decimals();
            value6[i] = Math.mulDiv(bal, price8, 10 ** (d + 2));
            total += value6[i];
        }
        wBps = new uint256[](n);
        if (total == 0) return wBps;
        for (uint256 i = 0; i < n; ++i) {
            wBps[i] = Math.mulDiv(10_000, value6[i], total);
        }
    }

    /// @dev Pull `amountIn` of `from` out of the vault (uses the pre-granted
    ///      allowance), swap through the router with an oracle-derived
    ///      minOut after the deviation breaker passes, and route the output
    ///      straight back to the vault.
    function _swapFromVault(address vault, address from, address to, uint256 amountIn, bool enforceDeviation)
        internal
        returns (uint256 amountOut)
    {
        IBasketView v = IBasketView(vault);
        uint256 outUsd8 = _referencePrice8(from == address(v.usdc()) ? to : from, vault);

        IStockSwapRouter.Route[] memory routes = new IStockSwapRouter.Route[](1);
        routes[0] = IStockSwapRouter.Route({from: from, to: to, stable: false, factory: routeFactory});

        // Deviation circuit breaker: probe the router's live price and refuse
        // to trade when it disagrees with the oracle by too much.
        if (enforceDeviation) {
            uint256 impliedUsd8 = _routerImpliedPrice8(from, to, address(v.usdc()), routes);
            uint256 diff = impliedUsd8 > outUsd8 ? impliedUsd8 - outUsd8 : outUsd8 - impliedUsd8;
            if (diff > Math.mulDiv(outUsd8, maxDeviationBps, 10_000)) {
                revert DeviationTooWide(from == address(v.usdc()) ? to : from, impliedUsd8, outUsd8, maxDeviationBps);
            }
        }

        uint256 minOut;
        {
            uint256 dFrom = IERC20Metadata(from).decimals();
            if (to == address(v.usdc())) {
                // Selling a leg for USDC: expected output in USDC-6.
                uint256 expected6 = Math.mulDiv(amountIn, outUsd8, 10 ** (dFrom + 2));
                minOut = Math.mulDiv(expected6, 10_000 - slippageBps, 10_000);
            } else {
                // Buying a leg with USDC: expected output in leg units.
                uint256 dTo = IERC20Metadata(to).decimals();
                uint256 expected = Math.mulDiv(amountIn, 10 ** (dTo + 2), outUsd8);
                minOut = Math.mulDiv(expected, 10_000 - slippageBps, 10_000);
            }
        }

        // Pre-trade execution check: quote the router and refuse to pull a
        // single unit from the vault if the live quote is already below the
        // oracle-derived floor. (The router re-checks `minOut` as well.)
        _checkQuote(routes, amountIn, minOut);

        IERC20(from).safeTransferFrom(vault, address(this), amountIn);
        IERC20(from).forceApprove(address(router), amountIn);
        uint256[] memory amounts =
            router.swapExactTokensForTokens(amountIn, minOut, routes, vault, block.timestamp + deadlineOffset);
        amountOut = amounts[amounts.length - 1];

        if (to == address(v.usdc())) {
            emit LegSold(vault, from, amountIn, amountOut);
        }
    }

    /// @dev Quote the router and refuse to trade when the live quote is below
    ///      the oracle-derived floor (defense in depth before pulling funds).
    function _checkQuote(IStockSwapRouter.Route[] memory routes, uint256 amountIn, uint256 minOut) internal view {
        uint256[] memory quote = router.getAmountsOut(amountIn, routes);
        uint256 quoted = quote[quote.length - 1];
        if (quoted < minOut) revert SlippageExceeded(quoted, minOut);
    }

    /// @dev Router-implied price (USD per whole token, 8 decimals) from a
    ///      small probe quote against USDC.
    function _routerImpliedPrice8(
        address from,
        address to,
        address usdc,
        IStockSwapRouter.Route[] memory routes
    ) internal view returns (uint256 impliedUsd8) {
        if (to == usdc) {
            // Selling stock: quote 0.01 token -> USDC-6. out6 = price6 / 100,
            // so price8 = price6 * 100 = out6 * 10_000.
            uint256 probe = 10 ** (IERC20Metadata(from).decimals() - 2); // 0.01 token
            uint256[] memory amounts = router.getAmountsOut(probe, routes);
            impliedUsd8 = amounts[1] * 10_000;
        } else {
            // Buying stock: quote $1 (1e6 USDC-6) -> token units.
            uint256[] memory amounts = router.getAmountsOut(1e6, routes);
            uint256 got = amounts[1];
            impliedUsd8 = got == 0 ? 0 : Math.mulDiv(1e14, 1, got); // 1e6 * 1e8 / got
        }
    }

    /// @dev Oracle price (8 dec) with the vault's own staleness bound applied.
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

    function _referencePrice8(address token, address vault) internal view returns (uint256 price8) {
        (price8,) = _requireFreshPrice(token, vault);
    }

    function _usd6ToTokens(uint256 usd6, uint256 price8, address token) internal view returns (uint256) {
        uint256 d = IERC20Metadata(token).decimals();
        return Math.mulDiv(usd6, 10 ** (d + 2), price8);
    }
}
