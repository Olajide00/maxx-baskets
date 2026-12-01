// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPriceOracle} from "../oracle/IPriceOracle.sol";
import {IBasketView, IPolicy} from "./IPolicy.sol";

/// @notice Inverse-volatility allocation policy — the basket tilts toward the
///      constituents whose oracle price has been STEADIEST over the lookback
///      window. This is the on-chain, gas-safe cousin of a vol-targeting ETF:
///      weight_i proportional to 1 / var_i, clamped to [minWeightBps,
///      maxWeightBps] per leg, normalized to exactly 10_000 bps.
/// @dev Volatility is estimated from completed observation windows: every time
///      `observe` is called at least `windowSeconds` after the last window
///      anchor, the return of the just-completed window is folded into a
///      Welford running variance (stored in 1e18 fixed point, i.e. a return of
///      +1% is 1e16). Before enough data exists (`count >= minObservations`
///      for EVERY leg) the policy falls back to equal weights, so a fresh
///      basket always has a valid, summing-to-10_000 target.
contract InverseVolPolicy is IPolicy, Ownable {
    using Math for uint256;

    IPriceOracle public immutable oracle;

    /// @notice Length of one observation window (seconds).
    uint256 public windowSeconds;
    /// @notice Completed windows required per leg before the vol signal is used.
    uint256 public minObservations;
    /// @notice Per-leg weight clamps (bps).
    uint256 public minWeightBps;
    uint256 public maxWeightBps;
    /// @notice Variance floor (1e18 scale). A perfectly flat price would make
    ///         1/var infinite; clamp it so weights stay finite.
    uint256 public constant MIN_VARIANCE_E18 = 1e12; // ~0.0001% daily vol

    struct Obs {
        uint256 anchorPrice8; // price at the window anchor
        uint256 lastPrice8; // last observed price
        uint64 anchorTime; // unix time of the anchor
        uint256 count; // completed windows folded into the estimate
        int256 meanE18; // Welford mean of window returns
        int256 m2E18; // Welford M2 (sum of squared deviations)
    }

    mapping(address token => Obs) private _obs;

    event Observed(address indexed token, uint256 priceUsd8, uint256 windowsRecorded);
    event ParamsSet(uint256 windowSeconds, uint256 minObservations, uint256 minWeightBps, uint256 maxWeightBps);

    error ZeroAddress();
    error ZeroValue();
    error BadClamps(); // min*n > 10_000 or max*n < 10_000

    constructor(
        address oracle_,
        uint256 windowSeconds_,
        uint256 minObservations_,
        uint256 minWeightBps_,
        uint256 maxWeightBps_,
        address owner_
    ) Ownable(owner_) {
        if (oracle_ == address(0)) revert ZeroAddress();
        if (windowSeconds_ == 0 || minObservations_ == 0) revert ZeroValue();
        _setParams(windowSeconds_, minObservations_, minWeightBps_, maxWeightBps_);
        oracle = IPriceOracle(oracle_);
    }

    function setParams(uint256 windowSeconds_, uint256 minObservations_, uint256 minWeightBps_, uint256 maxWeightBps_)
        external
        onlyOwner
    {
        _setParams(windowSeconds_, minObservations_, minWeightBps_, maxWeightBps_);
        emit ParamsSet(windowSeconds_, minObservations_, minWeightBps_, maxWeightBps_);
    }

    function _setParams(uint256 windowSeconds_, uint256 minObservations_, uint256 minWeightBps_, uint256 maxWeightBps_)
        internal
    {
        if (windowSeconds_ == 0 || minObservations_ == 0) revert ZeroValue();
        // Sample variance needs at least two completed windows.
        if (minObservations_ < 2) revert ZeroValue();
        // Per-basket feasibility is checked at read time (clamps that cannot
        // represent 10_000 bps for a given basket fall back to equal weights).
        if (maxWeightBps_ > 10_000 || minWeightBps_ > maxWeightBps_) revert BadClamps();
        windowSeconds = windowSeconds_;
        minObservations = minObservations_;
        minWeightBps = minWeightBps_;
        maxWeightBps = maxWeightBps_;
    }

    /// @inheritdoc IPolicy
    function observe(address vault) external {
        (address[] memory toks,) = IBasketView(vault).getBasket();
        for (uint256 i = 0; i < toks.length; ++i) {
            _observeToken(toks[i]);
        }
    }

    /// @dev Records the completed window (if one just closed) and stamps the
    ///      latest price. Reverting on a zero/unchanged feed is avoided: a
    ///      flat feed simply yields a zero-variance return sample.
    function _observeToken(address token) internal {
        (uint256 p8,) = oracle.getPriceData(token);
        Obs storage o = _obs[token];

        if (o.anchorTime == 0) {
            // First observation: anchor the window, nothing to record yet.
            o.anchorPrice8 = p8;
            o.lastPrice8 = p8;
            o.anchorTime = uint64(block.timestamp);
            emit Observed(token, p8, o.count);
            return;
        }

        if (block.timestamp - o.anchorTime >= windowSeconds) {
            // Window closed: fold the return anchor->last into Welford stats.
            int256 rE18 =
                (int256(o.lastPrice8) * int256(1e18)) / int256(o.anchorPrice8) - int256(1e18);
            uint256 count = o.count + 1;
            int256 meanE18 = o.meanE18;
            int256 delta = rE18 - meanE18;
            meanE18 += delta / int256(count);
            int256 delta2 = rE18 - meanE18;
            o.m2E18 += delta * delta2;
            o.meanE18 = meanE18;
            o.count = count;
            // Roll the anchor to the last observed price (approximates the
            // price `windowSeconds` ago when observations are regular).
            o.anchorPrice8 = o.lastPrice8;
            o.anchorTime = uint64(block.timestamp);
        }

        o.lastPrice8 = p8;
        emit Observed(token, p8, o.count);
    }

    /// @inheritdoc IPolicy
    function targetWeightsBps(address vault) external view returns (uint256[] memory w) {
        (address[] memory toks,) = IBasketView(vault).getBasket();
        uint256 n = toks.length;

        // The clamps must be able to represent 10_000 bps for THIS basket
        // size; otherwise fall back to equal weights rather than emit an
        // allocation that violates them.
        if (maxWeightBps * n < 10_000 || minWeightBps * n > 10_000) return _equalWeights(n);

        bool ready = true;
        uint256[] memory varE18 = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            Obs storage o = _obs[toks[i]];
            if (o.count < minObservations) {
                ready = false;
                break;
            }
            // Sample variance = M2 / (count - 1), floored at MIN_VARIANCE_E18.
            // Integer truncation can push M2 microscopically negative.
            uint256 v = o.m2E18 <= 0 ? 0 : uint256(o.m2E18) / (o.count - 1);
            varE18[i] = v < MIN_VARIANCE_E18 ? MIN_VARIANCE_E18 : v;
        }
        if (!ready) return _equalWeights(n);

        // score_i = 1e36 / var_i  =>  weight_i ~ score_i / sum(scores)
        uint256[] memory score = new uint256[](n);
        uint256 sumScore;
        for (uint256 i = 0; i < n; ++i) {
            score[i] = Math.mulDiv(1e36, 1e18, varE18[i]); // 1e18 scale
            sumScore += score[i];
        }

        w = new uint256[](n);
        uint256 assigned;
        for (uint256 i = 0; i < n; ++i) {
            w[i] = Math.mulDiv(10_000, score[i], sumScore);
            if (w[i] < minWeightBps) w[i] = minWeightBps;
            if (w[i] > maxWeightBps) w[i] = maxWeightBps;
            assigned += w[i];
        }
        _fixResidual(w, assigned);
        return w;
    }

    /// @dev Absorbs the rounding/clamping residual into the legs' spare
    ///      headroom (toward the cap when short, toward the floor when long)
    ///      so the allocation sums to exactly 10_000. The per-basket clamp
    ///      compatibility check guarantees the headroom always suffices.
    function _fixResidual(uint256[] memory w, uint256 assigned) internal view {
        uint256 residual = assigned > 10_000 ? assigned - 10_000 : 10_000 - assigned;
        // Safety valve: the compatibility check makes this unreachable, but a
        // bounded loop beats an infinite one.
        for (uint256 guard = 0; residual != 0 && guard <= w.length; ++guard) {
            uint256 bestHeadroom;
            uint256 idx = type(uint256).max;
            for (uint256 i = 0; i < w.length; ++i) {
                uint256 headroom = assigned > 10_000 ? w[i] - minWeightBps : maxWeightBps - w[i];
                if (headroom > bestHeadroom) {
                    bestHeadroom = headroom;
                    idx = i;
                }
            }
            if (idx == type(uint256).max || bestHeadroom == 0) return; // nothing to do
            uint256 take = residual < bestHeadroom ? residual : bestHeadroom;
            if (assigned > 10_000) w[idx] -= take;
            else w[idx] += take;
            residual -= take;
        }
    }

    function _equalWeights(uint256 n) internal pure returns (uint256[] memory w) {
        w = new uint256[](n);
        uint256 each = 10_000 / n;
        uint256 dust = 10_000 - each * n;
        for (uint256 i = 0; i < n; ++i) w[i] = each;
        w[0] += dust; // first leg absorbs the rounding dust
    }
}
