// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IPriceOracle} from "./IPriceOracle.sol";

/// @notice Owner-set price oracle for demos and tests (testnet only).
/// @dev Prices use the Chainlink convention: USD per whole token, 8 decimals.
///      Every price write stamps `updatedAt`, so the vault's staleness check works
///      with the mock exactly as it will with `ChainlinkPriceOracle`.
///      NEVER use this on mainnet: the owner can move prices arbitrarily.
contract StockPriceOracle is IPriceOracle, Ownable {
    mapping(address token => uint256) private _priceUsd8;
    mapping(address token => uint256) private _updatedAt;
    mapping(address token => bool) private _hasPrice;

    event PriceSet(address indexed token, uint256 priceUsd8);

    error UnpricedToken(address token);
    error ZeroPrice();
    error LengthMismatch();

    constructor(address owner_) Ownable(owner_) {}

    /// @notice Set the USD price (8 decimals) of one constituent.
    function setPrice(address token, uint256 priceUsd8) external onlyOwner {
        if (priceUsd8 == 0) revert ZeroPrice();
        _set(token, priceUsd8);
    }

    /// @notice Batch variant, convenient for the deploy script and demo scripts.
    function setPrices(address[] calldata tokens_, uint256[] calldata pricesUsd8) external onlyOwner {
        if (tokens_.length != pricesUsd8.length) revert LengthMismatch();
        for (uint256 i = 0; i < tokens_.length; ++i) {
            if (pricesUsd8[i] == 0) revert ZeroPrice();
            _set(tokens_[i], pricesUsd8[i]);
        }
    }

    /// @inheritdoc IPriceOracle
    function getPriceUsd8(address token) external view override returns (uint256) {
        if (!_hasPrice[token]) revert UnpricedToken(token);
        return _priceUsd8[token];
    }

    /// @inheritdoc IPriceOracle
    function getPriceData(address token)
        external
        view
        override
        returns (uint256 priceUsd8, uint256 updatedAt)
    {
        if (!_hasPrice[token]) revert UnpricedToken(token);
        return (_priceUsd8[token], _updatedAt[token]);
    }

    function _set(address token, uint256 priceUsd8) internal {
        _priceUsd8[token] = priceUsd8;
        _updatedAt[token] = block.timestamp;
        _hasPrice[token] = true;
        emit PriceSet(token, priceUsd8);
    }
}
