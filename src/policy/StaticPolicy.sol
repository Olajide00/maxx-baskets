// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {IBasketView, IPolicy} from "./IPolicy.sol";

/// @notice The classic ETF: a fixed prospectus, executed on-chain.
/// @dev Until M4 the vault's `weightsBps` was informational only. Attaching a
///      `StaticPolicy` to the rebalancer makes those weights *executable*:
///      whenever the basket drifts past the tolerance, anyone can trigger the
///      trades that pull it back to the published allocation.
contract StaticPolicy is IPolicy, Ownable {
    uint256[] private _weightsBps;

    error LengthMismatch();
    error BadWeightsSum();

    event WeightsSet(uint256[] weightsBps);

    constructor(uint256[] memory weightsBps_, address owner_) Ownable(owner_) {
        _set(weightsBps_);
    }

    function setWeightsBps(uint256[] calldata weightsBps_) external onlyOwner {
        _set(weightsBps_);
        emit WeightsSet(weightsBps_);
    }

    /// @inheritdoc IPolicy
    function targetWeightsBps(address vault) external view returns (uint256[] memory) {
        (, uint256[] memory current) = IBasketView(vault).getBasket();
        if (current.length != _weightsBps.length) revert LengthMismatch();
        return _weightsBps;
    }

    /// @notice No history to record for a static allocation.
    function observe(address) external pure {
        // intentionally empty
    }

    function _set(uint256[] memory weightsBps_) internal {
        uint256 sum;
        for (uint256 i = 0; i < weightsBps_.length; ++i) sum += weightsBps_[i];
        if (sum != 10_000) revert BadWeightsSum();
        _weightsBps = weightsBps_;
    }
}
