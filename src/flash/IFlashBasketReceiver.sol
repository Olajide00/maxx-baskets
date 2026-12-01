// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Callback for BasketVault.flashMintShares (ERC-3156-style flash
///         minting of whole basket shares).
/// @dev The receiver is minted `shares + fee`, runs its atomic strategy, and
///      must hold `shares + fee` again when the callback returns (the vault
///      burns them). Return `keccak256("BasketVault.onFlashMintShares")` on
///      success — anything else makes the whole transaction revert.
interface IFlashBasketReceiver {
    /// @param initiator Address that called `flashMintShares`.
    /// @param shares    Principal flash-minted (fee excluded).
    /// @param data      Opaque payload forwarded from the initiator.
    /// @return The success marker: `BasketVault.FLASH_CALLBACK_SUCCESS`.
    function onFlashMintShares(address initiator, uint256 shares, bytes calldata data)
        external
        returns (bytes32);
}
