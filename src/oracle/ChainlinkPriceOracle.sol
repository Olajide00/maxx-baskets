// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IPriceOracle} from "./IPriceOracle.sol";

/// @dev Minimal Chainlink V3 aggregator interface (the proxy interface the Base docs
///      say the Coinbase tokenized-equity feeds implement).
interface AggregatorV3Interface {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

/// @notice Production price adapter: one Chainlink feed per constituent token.
/// @dev Notes taken from the Base "List Tokenized Stocks" docs (verify before mainnet):
///      * Coinbase equity feeds report TOTAL RETURN values (underlying price x B20
///        multiplier), so token price = feed price. The vault values raw token balances,
///        so it must NOT multiply by the multiplier again.
///      * Feeds run 24/5. Off-hours, weekends, holidays and corporate-action pauses the
///        feed holds its last value and `updatedAt` stops moving while the call still
///        succeeds. The vault's `maxPriceAge` catches a DEAD feed; it cannot detect a
///        market that is merely closed, which is why USDC deposits also carry an
///        entry fee and an owner pause switch.
///      * Prices are returned with 8 decimals regardless of the feed's own decimals.
contract ChainlinkPriceOracle is IPriceOracle, Ownable {
    struct Feed {
        AggregatorV3Interface aggregator;
        uint8 decimals;
    }

    mapping(address token => Feed) public feeds;

    event FeedSet(address indexed token, address indexed feed, uint8 feedDecimals);

    error UnpricedToken(address token);
    error InvalidFeed(address feed);
    error InvalidAnswer(address token, int256 answer);
    error IncompleteRound(address token);

    constructor(address owner_) Ownable(owner_) {}

    /// @notice Point `token` at a Chainlink feed (the proxy address, not the aggregator).
    function setFeed(address token, address feed) external onlyOwner {
        if (token == address(0) || feed == address(0)) revert InvalidFeed(feed);
        uint8 feedDecimals = AggregatorV3Interface(feed).decimals();
        if (feedDecimals > 18) revert InvalidFeed(feed);
        feeds[token] = Feed({aggregator: AggregatorV3Interface(feed), decimals: feedDecimals});
        emit FeedSet(token, feed, feedDecimals);
    }

    /// @inheritdoc IPriceOracle
    function getPriceUsd8(address token) external view override returns (uint256 priceUsd8) {
        (priceUsd8,) = getPriceData(token);
    }

    /// @inheritdoc IPriceOracle
    function getPriceData(address token)
        public
        view
        override
        returns (uint256 priceUsd8, uint256 updatedAt)
    {
        Feed memory f = feeds[token];
        if (address(f.aggregator) == address(0)) revert UnpricedToken(token);

        (, int256 answer,, uint256 ts,) = f.aggregator.latestRoundData();
        if (answer <= 0) revert InvalidAnswer(token, answer);
        if (ts == 0) revert IncompleteRound(token);

        uint256 raw = uint256(answer);
        if (f.decimals < 8) {
            priceUsd8 = raw * (uint256(10) ** (8 - uint256(f.decimals)));
        } else if (f.decimals > 8) {
            priceUsd8 = raw / (uint256(10) ** (uint256(f.decimals) - 8));
        } else {
            priceUsd8 = raw;
        }
        if (priceUsd8 == 0) revert InvalidAnswer(token, answer);
        updatedAt = ts;
    }
}
