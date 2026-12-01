// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IBasketView} from "../policy/IPolicy.sol";
import {StockPriceOracle} from "../oracle/StockPriceOracle.sol";

/// @title CorporateActions — the ops console for real equity-market events,
///        executed as code instead of a spreadsheet.
/// @notice Stock splits are the corporate action every tokenized-equity
///         platform eventually fumbles: the issuer multiplies token balances
///         and halves the price, and every protocol that holds the token must
///         re-value WITHOUT moving NAV per share. This contract turns a split
///         into a two-phase, verifiable workflow:
///
///         1. `announceSplit` (vault owner): snapshots the pre-split price
///            and the vault's NAV per share.
///         2. The issuer adjusts token balances and the oracle owner sets the
///            new price (their own contracts, their own authority).
///         3. `confirmSplit` (PERMISSIONLESS): anyone can prove the split was
///            executed correctly — the new price must match the announced
///            ratio, and the vault's NAV per share must be continuous. If
///            either check fails the split stays unconfirmed and the proof
///            revert names the discrepancy.
///
///         Nothing about a split is trusted; it is proven on-chain.
/// @dev Split convention: numerator/denominator = multiplier on share count.
///      A classic 2:1 forward split is (numerator = 2, denominator = 1):
///      holders get 2x shares, price halves. A 1:10 reverse split is (1, 10).
contract CorporateActions is Ownable {
    struct SplitIntent {
        uint256 numerator;
        uint256 denominator;
        uint256 oldPriceUsd8;
        uint256 navPerShareBeforeUsd6;
        uint64 announcedAt;
        bool active;
    }

    IBasketView public immutable vault;
    StockPriceOracle public immutable oracle;

    /// @notice Tolerance for the NAV continuity check (bps of NAV per share).
    ///         Covers the rounding dust of price ratios on odd prices.
    uint256 public navToleranceBps = 50;

    mapping(address token => SplitIntent) public splits;

    event SplitAnnounced(
        address indexed token, uint256 numerator, uint256 denominator, uint256 oldPriceUsd8, uint256 navPerShareBeforeUsd6
    );
    event SplitConfirmed(address indexed token, uint256 newPriceUsd8, uint256 navPerShareAfterUsd6);
    event SplitCancelled(address indexed token);
    event NavToleranceUpdated(uint256 toleranceBps);

    error NotVaultOwner();
    error BadSplitRatios();
    error ZeroPrice();
    error NoActiveSplit(address token);
    error PriceMismatch(uint256 expectedUsd8, uint256 actualUsd8);
    error NavDiscontinuity(uint256 navPerShareBeforeUsd6, uint256 navPerShareAfterUsd6, uint256 toleranceBps);

    constructor(address vault_, address oracle_, address owner_) Ownable(owner_) {
        vault = IBasketView(vault_);
        oracle = StockPriceOracle(oracle_);
    }

    function setNavToleranceBps(uint256 toleranceBps) external onlyOwner {
        navToleranceBps = toleranceBps;
        emit NavToleranceUpdated(toleranceBps);
    }

    // ---------------------------------------------------------------- phases

    /// @notice Phase 1: snapshot the pre-split state. Only the vault owner.
    function announceSplit(address token, uint256 numerator, uint256 denominator) external {
        if (msg.sender != vault.owner()) revert NotVaultOwner();
        if (numerator == 0 || denominator == 0) revert BadSplitRatios();
        (uint256 priceUsd8,) = oracle.getPriceData(token);
        if (priceUsd8 == 0) revert ZeroPrice();

        splits[token] = SplitIntent({
            numerator: numerator,
            denominator: denominator,
            oldPriceUsd8: priceUsd8,
            navPerShareBeforeUsd6: vault.navPerShareUsd6(),
            announcedAt: uint64(block.timestamp),
            active: true
        });
        emit SplitAnnounced(token, numerator, denominator, priceUsd8, splits[token].navPerShareBeforeUsd6);
    }

    /// @notice Abort an announcement (e.g. the corporate action was postponed).
    function cancelSplit(address token) external {
        if (msg.sender != vault.owner()) revert NotVaultOwner();
        if (!splits[token].active) revert NoActiveSplit(token);
        delete splits[token];
        emit SplitCancelled(token);
    }

    /// @notice Phase 2: permissionless proof. The oracle price must equal the
    ///         announced ratio's implication and the vault's NAV per share
    ///         must be continuous. Clears the intent on success.
    function confirmSplit(address token) external {
        SplitIntent memory s = splits[token];
        if (!s.active) revert NoActiveSplit(token);

        (uint256 newPriceUsd8,) = oracle.getPriceData(token);
        uint256 expectedUsd8 = s.oldPriceUsd8 * s.denominator / s.numerator;
        // The only accepted deviation is the rounding dust of the ratio
        // itself (~1 ppm of the price).
        uint256 dust = expectedUsd8 / 1_000_000 + 1;
        uint256 priceDiff =
            newPriceUsd8 > expectedUsd8 ? newPriceUsd8 - expectedUsd8 : expectedUsd8 - newPriceUsd8;
        if (priceDiff > dust) revert PriceMismatch(expectedUsd8, newPriceUsd8);

        uint256 navAfter = vault.navPerShareUsd6();
        uint256 navDiff = navAfter > s.navPerShareBeforeUsd6
            ? navAfter - s.navPerShareBeforeUsd6
            : s.navPerShareBeforeUsd6 - navAfter;
        if (navDiff > s.navPerShareBeforeUsd6 * navToleranceBps / 10_000) {
            revert NavDiscontinuity(s.navPerShareBeforeUsd6, navAfter, navToleranceBps);
        }

        delete splits[token];
        emit SplitConfirmed(token, newPriceUsd8, navAfter);
    }

    /// @notice Dividend distribution note: when a constituent pays a cash
    ///         dividend to token holders, the vault's idle-USDC balance rises
    ///         and NAV per share drifts up. Holders can realize their slice
    ///         via the existing cash-only redemption (`redeemSkipping` with
    ///         all leg bits set), and the rebalancer's `deployCash`
    ///         reinvests the rest (DRIP). No extra accounting, no double-pay
    ///         risk — kept out of storage on purpose.
    function dividendPolicyNote() external pure returns (string memory) {
        return "Cash dividends accrue to NAV; realize via cash-only redeem or DRIP via BasketRebalancer.deployCash.";
    }
}
