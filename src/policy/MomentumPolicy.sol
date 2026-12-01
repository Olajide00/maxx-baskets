// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPriceOracle} from "../oracle/IPriceOracle.sol";
import {IBasketView, IPolicy} from "./IPolicy.sol";

/// @notice Momentum allocation policy — an on-chain quant rule that is
///      normally reserved for discretionary hedge funds: rank the basket's
///      constituents by price return over the lookback window, put the whole
///      allocation into the `topK` strongest names (equal weight), drop the
///      rest. Nobody has run ranking-based equity allocation as executable
///      code on tokenized stocks — this is the "self-rotating ETF" demo.
/// @dev Signal per leg = current oracle price / price at the last window
///      anchor (recorded by `observe`). Until every leg has a fresh anchor
///      (or the anchors are older than 3 windows) the policy falls back to
///      equal weights so the returned allocation is always valid.
contract MomentumPolicy is IPolicy, Ownable {
    using Math for uint256;

    IPriceOracle public immutable oracle;

    /// @notice Lookback window (seconds) between anchor rolls.
    uint256 public windowSeconds;
    /// @notice How many of the strongest legs hold the allocation.
    uint256 public topK;

    struct Obs {
        uint256 anchorPrice8;
        uint256 lastPrice8;
        uint64 anchorTime;
    }

    mapping(address token => Obs) private _obs;

    event Observed(address indexed token, uint256 priceUsd8);
    event ParamsSet(uint256 windowSeconds, uint256 topK);

    error ZeroAddress();
    error ZeroValue();

    constructor(address oracle_, uint256 windowSeconds_, uint256 topK_, address owner_)
        Ownable(owner_)
    {
        if (oracle_ == address(0)) revert ZeroAddress();
        if (windowSeconds_ == 0 || topK_ == 0) revert ZeroValue();
        oracle = IPriceOracle(oracle_);
        windowSeconds = windowSeconds_;
        topK = topK_;
    }

    function setParams(uint256 windowSeconds_, uint256 topK_) external onlyOwner {
        if (windowSeconds_ == 0 || topK_ == 0) revert ZeroValue();
        windowSeconds = windowSeconds_;
        topK = topK_;
        emit ParamsSet(windowSeconds_, topK_);
    }

    /// @inheritdoc IPolicy
    function observe(address vault) external {
        (address[] memory toks,) = IBasketView(vault).getBasket();
        for (uint256 i = 0; i < toks.length; ++i) {
            address token = toks[i];
            (uint256 p8,) = oracle.getPriceData(token);
            Obs storage o = _obs[token];
            if (o.anchorTime != 0 && block.timestamp - o.anchorTime >= windowSeconds) {
                // Roll: the anchor becomes the price at the window boundary.
                o.anchorPrice8 = o.lastPrice8;
                o.anchorTime = uint64(block.timestamp);
            }
            if (o.anchorTime == 0) {
                o.anchorPrice8 = p8;
                o.anchorTime = uint64(block.timestamp);
            }
            o.lastPrice8 = p8;
            emit Observed(token, p8);
        }
    }

    /// @inheritdoc IPolicy
    function targetWeightsBps(address vault) external view returns (uint256[] memory w) {
        (address[] memory toks,) = IBasketView(vault).getBasket();
        uint256 n = toks.length;

        // Growth factor over the window (1e18 = flat). A leg with no anchor
        // makes the ranking incomplete -> equal-weight fallback.
        uint256[] memory growth = new uint256[](n);
        bool ready = true;
        for (uint256 i = 0; i < n; ++i) {
            Obs storage o = _obs[toks[i]];
            if (o.anchorTime == 0 || block.timestamp - o.anchorTime > 3 * windowSeconds) {
                ready = false;
                break;
            }
            (uint256 p8,) = oracle.getPriceData(toks[i]);
            growth[i] = Math.mulDiv(p8, 1e18, o.anchorPrice8);
        }
        if (!ready) return _equalWeights(n);

        // Selection ranking: find the topK legs by growth. O(n * topK), fine
        // for baskets of <= 32 legs.
        uint256 k = topK > n ? n : topK;
        bool[] memory picked = new bool[](n);
        w = new uint256[](n);
        uint256 each = 10_000 / k;
        uint256 dust = 10_000 - each * k;
        bool first = true;
        for (uint256 rank = 0; rank < k; ++rank) {
            uint256 bestIdx = type(uint256).max;
            uint256 bestGrowth;
            for (uint256 i = 0; i < n; ++i) {
                if (!picked[i] && (bestIdx == type(uint256).max || growth[i] > bestGrowth)) {
                    bestIdx = i;
                    bestGrowth = growth[i];
                }
            }
            picked[bestIdx] = true;
            w[bestIdx] = first ? each + dust : each; // strongest leg absorbs dust
            first = false;
        }
        return w;
    }

    function _equalWeights(uint256 n) internal pure returns (uint256[] memory w) {
        w = new uint256[](n);
        uint256 each = 10_000 / n;
        uint256 dust = 10_000 - each * n;
        for (uint256 i = 0; i < n; ++i) w[i] = each;
        w[0] += dust;
    }
}
