// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPriceOracle} from "./oracle/IPriceOracle.sol";

/// @title BasketVault
/// @notice One programmable stock basket on Base (MaxxBaskets, M2 skeleton, hardened).
///
/// Model
/// -----
/// * The vault is itself the basket share token: ERC-20, 18 decimals, $1 anchor.
/// * Three ways in/out, from safest to most oracle-dependent:
///     1. `depositInKind` / `redeem`  : pro-rata slices of EVERY holding in raw token
///        units. No oracle is read, so oracle lag, stale feeds and market hours cannot
///        move value between holders. This is the path market makers / LPs should use.
///     2. `deposit` (USDC)            : shares are minted at oracle NAV, so this path is
///        exposed to oracle lag. It is protected by an entry fee that stays in the
///        vault, a `minSharesOut` slippage bound, a staleness check, and an owner pause.
///     3. `seedBasket` (owner only)   : in-kind contribution of one constituent, priced
///        by the oracle like a USDC deposit (no fee).
///
/// What changed versus the first version (see PATCH_NOTES.md for the reasoning)
/// ---------------------------------------------------------------------------
/// * Token decimals are read once at construction and used in NAV maths (the old code
///   silently assumed 6-decimal tokens; an 18-decimal stock overstated NAV by 1e12).
/// * `deposit` takes `minSharesOut`, reverts on zero shares, and charges `depositFeeBps`.
/// * Optional staleness bound `maxPriceAge` and an owner pause for USDC deposits.
/// * `redeemSkipping` lets a holder forgo one asset (e.g. one a B20 transfer policy or a
///   pause currently blocks) instead of having the whole redemption revert.
/// * SafeERC20 for every transfer; duplicate / zero / USDC tokens rejected in the basket.
///
/// Still true (deliberate simplifications)
/// ---------------------------------------
/// * USDC deposits sit idle until M3 adds a rebalance route through a Base DEX.
///   `weightsBps` is informational until then.
/// * The owner controls fee, staleness bound, pause flag and (with the mock oracle) the
///   prices. Production should use `ChainlinkPriceOracle` and a multisig owner.
/// * Staleness checks catch a dead feed, NOT a closed market. Equity feeds are 24/5 and
///   hold their last value overnight/weekends while the token trades 24/7. The fee and
///   `setUsdcDepositsPaused` are the controls for that, and a large gap can still beat a
///   100 bps fee, so pause USDC deposits around earnings/open/close if you run this live.
contract BasketVault is ERC20, Ownable, ReentrancyGuard {
    using Math for uint256;
    using SafeERC20 for IERC20;

    /// @notice Deposit stablecoin. Must be 6 decimals (USDC-shaped); enforced in constructor.
    IERC20 public immutable usdc;
    /// @notice Price source for constituents (USD per whole token, 8 decimals).
    IPriceOracle public immutable oracle;

    /// @notice Constituent tokenized-stock addresses, basket order.
    address[] public tokens;
    /// @notice Target weights in basis points, aligned with `tokens`; sums to 10_000.
    uint256[] public weightsBps;

    /// @notice Entry fee on USDC deposits, in bps. The fee stays in the vault and accrues
    ///         to existing holders. Default 100 bps, capped at MAX_DEPOSIT_FEE_BPS.
    uint256 public depositFeeBps = 100;
    /// @notice Max age in seconds of the oldest price used when minting shares. 0 = off.
    ///         Must be >= the feed heartbeat (Chainlink equity feeds: 24h) when enabled.
    uint256 public maxPriceAge;
    /// @notice Owner kill-switch for the oracle-priced USDC path. In-kind paths stay open.
    bool public usdcDepositsPaused;

    /// @dev Per-token divisor: raw units * price8 / divisor = USD with 6 decimals,
    ///      i.e. 10 ** (tokenDecimals + 2). For 6-decimal tokens this is 1e8, as before.
    uint256[] private _priceDivisor;

    uint256 private constant BPS_DENOM = 10_000;
    /// @dev Bridges the 6-decimal USD world to 18-decimal shares: $1 = 1e18 shares.
    uint256 private constant SHARE_SCALE = 1e12;
    uint256 public constant MAX_DEPOSIT_FEE_BPS = 500;
    /// @notice Redemptions may never leave a non-zero supply below this (1e-6 of a share).
    ///         Stops the "redeem down to 1 wei of shares, donate, then round the next
    ///         depositor to zero" inflation attack. Full exit (supply -> 0) is still allowed.
    uint256 public constant MIN_SUPPLY = 1e12;
    uint256 private constant MAX_TOKENS = 32;
    uint8 private constant MAX_TOKEN_DECIMALS = 30;

    event Deposited(address indexed account, uint256 usdcIn, uint256 sharesMinted);
    event DepositedInKind(address indexed account, uint256 sharesMinted, uint256 usdcIn, uint256[] tokenAmounts);
    event Seeded(address indexed token, uint256 amountIn, uint256 sharesMinted);
    event Redeemed(address indexed account, uint256 sharesBurned, uint256 usdcOut, uint256[] tokenAmounts);
    event DepositFeeUpdated(uint256 feeBps);
    event MaxPriceAgeUpdated(uint256 maxAgeSeconds);
    event UsdcDepositsPausedUpdated(bool paused);

    error ZeroAmount();
    error ZeroShares();
    error EmptyBasket();
    error EmptyVault();
    error LengthMismatch();
    error BadWeightsSum();
    error TooManyTokens();
    error BadToken(address token);
    error DuplicateToken(address token);
    error BadDecimals(address token, uint8 decimals);
    error UsdcNotSixDecimals();
    error NotInBasket(address token);
    error InsufficientShares();
    error SlippageExceeded(uint256 sharesOut, uint256 minSharesOut);
    error InKindLimitExceeded(uint256 index, uint256 needed, uint256 limit);
    error NothingToDeposit();
    error StalePrice(uint256 ageSeconds, uint256 maxAgeSeconds);
    error UsdcDepositsPaused();
    error FeeTooHigh();
    error BadSkipMask();
    error BelowMinSupply(uint256 remainingSupply);

    constructor(
        string memory name_,
        string memory symbol_,
        address usdc_,
        address oracle_,
        address[] memory tokens_,
        uint256[] memory weightsBps_,
        address owner_
    ) ERC20(name_, symbol_) Ownable(owner_) {
        if (IERC20Metadata(usdc_).decimals() != 6) revert UsdcNotSixDecimals();
        // Split out of the constructor to stay well clear of "stack too deep".
        _validateAndRecordBasket(usdc_, tokens_, weightsBps_);

        usdc = IERC20(usdc_);
        oracle = IPriceOracle(oracle_);
        tokens = tokens_;
        weightsBps = weightsBps_;
    }

    /// @dev Basket sanity checks + per-token decimals scan. Order of checks matters to
    ///      the tests: empty, then length mismatch, then per-token checks, then weights.
    function _validateAndRecordBasket(address usdc_, address[] memory tokens_, uint256[] memory weightsBps_)
        internal
    {
        uint256 n = tokens_.length;
        if (n == 0) revert EmptyBasket();
        if (n != weightsBps_.length) revert LengthMismatch();
        if (n > MAX_TOKENS) revert TooManyTokens();

        uint256 sum;
        for (uint256 i = 0; i < n; ++i) {
            address t = tokens_[i];
            if (t == address(0) || t == usdc_) revert BadToken(t);
            // A duplicated constituent would be counted twice in NAV and in redemptions.
            for (uint256 j = 0; j < i; ++j) {
                if (tokens_[j] == t) revert DuplicateToken(t);
            }
            uint8 d = IERC20Metadata(t).decimals();
            if (d > MAX_TOKEN_DECIMALS) revert BadDecimals(t, d);
            _priceDivisor.push(uint256(10) ** (uint256(d) + 2));
            sum += weightsBps_[i];
        }
        if (sum != BPS_DENOM) revert BadWeightsSum();
    }

    // ------------------------------------------------------------------ views

    /// @notice Number of constituents.
    function basketSize() external view returns (uint256) {
        return tokens.length;
    }

    /// @notice Full composition: constituent addresses + target weights (bps).
    function getBasket() external view returns (address[] memory, uint256[] memory) {
        return (tokens, weightsBps);
    }

    /// @notice Total value held by the vault: idle USDC + constituents at oracle
    ///         prices. 6 decimals.
    function totalNavUsd6() public view returns (uint256 nav) {
        (nav,) = _nav();
    }

    /// @notice NAV per whole share, 6 decimals ($1.000000 = 1_000_000). Anchors
    ///         at $1 while the vault is empty.
    function navPerShareUsd6() external view returns (uint256) {
        uint256 supply = totalSupply();
        return supply == 0 ? 1e6 : totalNavUsd6().mulDiv(1e18, supply);
    }

    /// @notice Simulate a USDC deposit: shares minted after the entry fee. Does not apply
    ///         the staleness check (the real call does).
    function previewDeposit(uint256 usdcIn) external view returns (uint256) {
        return _sharesForValue(_netOfFee(usdcIn), false);
    }

    /// @notice Simulate an in-kind deposit for `shares`: the USDC and constituent
    ///         amounts (aligned with `tokens`) that would have to be supplied.
    function previewDepositInKind(uint256 shares)
        external
        view
        returns (uint256 usdcIn, uint256[] memory amounts)
    {
        return _inKindAmounts(shares);
    }

    /// @notice Simulate a redemption. Returns the idle-USDC slice and the
    ///         constituent slices aligned with `tokens`.
    function previewRedeem(uint256 shares)
        external
        view
        returns (uint256 usdcOut, uint256[] memory amounts)
    {
        return _payoutForShares(shares);
    }

    // -------------------------------------------------------------- owner only

    /// @notice Contribute constituent inventory in exchange for shares minted at oracle
    ///         NAV (no fee). Intended for the market maker bootstrapping the vault.
    function seedBasket(address token, uint256 amount) external onlyOwner nonReentrant returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        uint256 idx = _indexOf(token);

        (uint256 price, uint256 updatedAt) = oracle.getPriceData(token);
        _requireFresh(updatedAt);
        uint256 valueUsd6 = amount.mulDiv(price, _priceDivisor[idx]);

        shares = _sharesForValue(valueUsd6, true);
        if (shares == 0) revert ZeroShares();

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        _mint(msg.sender, shares);
        emit Seeded(token, amount, shares);
    }

    /// @notice Set the USDC entry fee (bps, stays in the vault). Max 500.
    function setDepositFeeBps(uint256 feeBps) external onlyOwner {
        if (feeBps > MAX_DEPOSIT_FEE_BPS) revert FeeTooHigh();
        depositFeeBps = feeBps;
        emit DepositFeeUpdated(feeBps);
    }

    /// @notice Set the maximum accepted price age in seconds (0 disables the check).
    function setMaxPriceAge(uint256 maxAgeSeconds) external onlyOwner {
        maxPriceAge = maxAgeSeconds;
        emit MaxPriceAgeUpdated(maxAgeSeconds);
    }

    /// @notice Pause / unpause the oracle-priced USDC deposit path (e.g. around market
    ///         open/close or earnings). In-kind deposit and every redemption stay open.
    function setUsdcDepositsPaused(bool paused) external onlyOwner {
        usdcDepositsPaused = paused;
        emit UsdcDepositsPausedUpdated(paused);
    }

    // ------------------------------------------------------------------ users

    /// @notice Deposit USDC, mint shares at current oracle NAV after the entry fee.
    /// @param usdcIn        USDC to deposit (6 decimals).
    /// @param minSharesOut  Revert if fewer shares than this would be minted.
    function deposit(uint256 usdcIn, uint256 minSharesOut) external nonReentrant returns (uint256 shares) {
        if (usdcIn == 0) revert ZeroAmount();
        if (usdcDepositsPaused) revert UsdcDepositsPaused();

        // NAV is read BEFORE the transfer, so the deposit is excluded from it.
        shares = _sharesForValue(_netOfFee(usdcIn), true);
        if (shares == 0) revert ZeroShares();
        if (shares < minSharesOut) revert SlippageExceeded(shares, minSharesOut);

        usdc.safeTransferFrom(msg.sender, address(this), usdcIn);
        _mint(msg.sender, shares);

        emit Deposited(msg.sender, usdcIn, shares);
    }

    /// @notice Oracle-free deposit: mint `shares` by supplying the pro-rata slice of every
    ///         holding (idle USDC + each constituent), rounded up in the vault's favour.
    /// @param shares      Shares to mint.
    /// @param maxAmounts  Per-constituent caps (aligned with `tokens`), protects against
    ///                    the vault's balances changing before inclusion.
    /// @param maxUsdcIn   Cap on the idle-USDC leg.
    function depositInKind(uint256 shares, uint256[] calldata maxAmounts, uint256 maxUsdcIn)
        external
        nonReentrant
        returns (uint256 usdcIn, uint256[] memory amounts)
    {
        if (shares == 0) revert ZeroAmount();
        uint256 n = tokens.length;
        if (maxAmounts.length != n) revert LengthMismatch();

        (usdcIn, amounts) = _inKindAmounts(shares);
        if (usdcIn > maxUsdcIn) revert InKindLimitExceeded(n, usdcIn, maxUsdcIn);
        for (uint256 i = 0; i < n; ++i) {
            if (amounts[i] > maxAmounts[i]) revert InKindLimitExceeded(i, amounts[i], maxAmounts[i]);
        }

        if (usdcIn > 0) usdc.safeTransferFrom(msg.sender, address(this), usdcIn);
        for (uint256 i = 0; i < n; ++i) {
            if (amounts[i] > 0) IERC20(tokens[i]).safeTransferFrom(msg.sender, address(this), amounts[i]);
        }
        _mint(msg.sender, shares);

        emit DepositedInKind(msg.sender, shares, usdcIn, amounts);
    }

    /// @notice Burn `shares`, receive a pro-rata slice of every holding
    ///         (constituents + idle USDC). Reverts if any asset transfer reverts; use
    ///         `redeemSkipping` to forgo an asset that is currently blocked.
    function redeem(uint256 shares) external nonReentrant returns (uint256 usdcOut, uint256[] memory amounts) {
        return _redeem(shares, 0);
    }

    /// @notice Like `redeem`, but forgo the assets whose bit is set in `skipMask`:
    ///         bit i skips `tokens[i]`, bit `tokens.length` skips idle USDC. Skipped
    ///         slices STAY in the vault (they accrue to the remaining holders), so only
    ///         use this when an asset's transfer is reverting for you.
    function redeemSkipping(uint256 shares, uint256 skipMask)
        external
        nonReentrant
        returns (uint256 usdcOut, uint256[] memory amounts)
    {
        return _redeem(shares, skipMask);
    }

    // -------------------------------------------------------------- internals

    function _redeem(uint256 shares, uint256 skipMask)
        internal
        returns (uint256 usdcOut, uint256[] memory amounts)
    {
        if (shares == 0) revert ZeroAmount();
        uint256 n = tokens.length;
        if ((skipMask >> (n + 1)) != 0) revert BadSkipMask();

        (usdcOut, amounts) = _payoutForShares(shares);
        if ((skipMask & (uint256(1) << n)) != 0) usdcOut = 0;
        for (uint256 i = 0; i < n; ++i) {
            if ((skipMask & (uint256(1) << i)) != 0) amounts[i] = 0;
        }

        _burn(msg.sender, shares);
        uint256 remaining = totalSupply();
        if (remaining != 0 && remaining < MIN_SUPPLY) revert BelowMinSupply(remaining);
        if (usdcOut > 0) usdc.safeTransfer(msg.sender, usdcOut);
        for (uint256 i = 0; i < n; ++i) {
            if (amounts[i] > 0) IERC20(tokens[i]).safeTransfer(msg.sender, amounts[i]);
        }

        emit Redeemed(msg.sender, shares, usdcOut, amounts);
    }

    /// @dev NAV (6 decimals) and the oldest `updatedAt` among the prices actually used
    ///      (type(uint256).max if no constituent is held, so nothing was priced).
    function _nav() internal view returns (uint256 nav, uint256 oldest) {
        nav = usdc.balanceOf(address(this));
        oldest = type(uint256).max;
        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            address token = tokens[i];
            uint256 bal = IERC20(token).balanceOf(address(this));
            if (bal == 0) continue;
            (uint256 price, uint256 updatedAt) = oracle.getPriceData(token);
            nav += bal.mulDiv(price, _priceDivisor[i]);
            if (updatedAt < oldest) oldest = updatedAt;
        }
    }

    /// @dev Revert if the oldest price used is older than `maxPriceAge` (when enabled).
    function _requireFresh(uint256 oldest) internal view {
        uint256 maxAge = maxPriceAge;
        if (maxAge == 0 || oldest == type(uint256).max) return;
        if (block.timestamp > oldest) {
            uint256 age = block.timestamp - oldest;
            if (age > maxAge) revert StalePrice(age, maxAge);
        }
    }

    /// @dev USDC amount that is actually credited toward shares; the rest is the fee.
    function _netOfFee(uint256 usdcIn) internal view returns (uint256) {
        return usdcIn.mulDiv(BPS_DENOM - depositFeeBps, BPS_DENOM);
    }

    /// @dev Shares for `valueUsd6` of value: empty vault anchors $1 = 1e18 shares,
    ///      otherwise pro-rata against NAV (the contribution is not yet in NAV).
    function _sharesForValue(uint256 valueUsd6, bool enforceFresh) internal view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return valueUsd6 * SHARE_SCALE;
        (uint256 nav, uint256 oldest) = _nav();
        if (enforceFresh) _requireFresh(oldest);
        return valueUsd6.mulDiv(supply, nav);
    }

    /// @dev Pro-rata amounts to supply for `shares`, rounded UP. No oracle involved.
    function _inKindAmounts(uint256 shares)
        internal
        view
        returns (uint256 usdcIn, uint256[] memory amounts)
    {
        uint256 supply = totalSupply();
        if (supply == 0) revert EmptyVault();

        bool paysSomething;
        usdcIn = usdc.balanceOf(address(this)).mulDiv(shares, supply, Math.Rounding.Ceil);
        paysSomething = usdcIn > 0;

        uint256 n = tokens.length;
        amounts = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            uint256 bal = IERC20(tokens[i]).balanceOf(address(this));
            if (bal == 0) continue;
            amounts[i] = bal.mulDiv(shares, supply, Math.Rounding.Ceil);
            if (amounts[i] > 0) paysSomething = true;
        }
        if (!paysSomething) revert NothingToDeposit();
    }

    /// @dev Pro-rata payout slices for `shares`, rounded DOWN. Caller must hold `shares`;
    ///      `_redeem` enforces that via `_burn` before any transfer.
    function _payoutForShares(uint256 shares)
        internal
        view
        returns (uint256 usdcOut, uint256[] memory amounts)
    {
        uint256 supply = totalSupply();
        if (shares > supply) revert InsufficientShares();

        usdcOut = usdc.balanceOf(address(this)).mulDiv(shares, supply);
        uint256 n = tokens.length;
        amounts = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            uint256 bal = IERC20(tokens[i]).balanceOf(address(this));
            if (bal > 0) amounts[i] = bal.mulDiv(shares, supply);
        }
    }

    function _indexOf(address token) internal view returns (uint256) {
        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; ++i) {
            if (tokens[i] == token) return i;
        }
        revert NotInBasket(token);
    }
}
