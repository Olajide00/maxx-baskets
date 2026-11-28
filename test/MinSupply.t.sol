// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";

/// @notice Regression tests for the tiny-supply share-inflation attack.
/// Attack without the fix: sole holder redeems all but 1 wei of shares, donates USDC
/// straight to the vault, then the next depositor's shares round down (loses ~25% of a
/// 1.9x deposit in the Python model of the vault maths).
contract MinSupplyTest is Test {
    MockToken internal usdc;
    MockToken internal stock;
    StockPriceOracle internal oracle;
    BasketVault internal vault;

    address internal owner = makeAddr("owner");
    address internal attacker = makeAddr("attacker");
    address internal victim = makeAddr("victim");

    function setUp() public {
        vm.startPrank(owner);
        usdc = new MockToken("USD Coin", "USDC", 6, owner);
        stock = new MockToken("Mock Stock", "mSTK", 6, owner);
        oracle = new StockPriceOracle(owner);
        oracle.setPrice(address(stock), 100e8);

        address[] memory toks = new address[](1);
        toks[0] = address(stock);
        uint256[] memory w = new uint256[](1);
        w[0] = 10_000;
        vault = new BasketVault("x", "x", address(usdc), address(oracle), toks, w, owner);
        vault.setDepositFeeBps(0);

        usdc.mint(attacker, 2_000e6);
        usdc.mint(victim, 2_000e6);
        vm.stopPrank();

        vm.prank(attacker);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(victim);
        usdc.approve(address(vault), type(uint256).max);
    }

    function test_CannotRedeemDownToDust() public {
        vm.startPrank(attacker);
        uint256 shares = vault.deposit(1_000e6, 0);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.BelowMinSupply.selector, 1));
        vault.redeem(shares - 1);
        vm.stopPrank();
    }

    function test_CanLeaveExactlyMinSupplyAndCanFullyExit() public {
        vm.startPrank(attacker);
        uint256 shares = vault.deposit(1_000e6, 0);
        vault.redeem(shares - vault.MIN_SUPPLY()); // leaves exactly MIN_SUPPLY: allowed
        assertEq(vault.totalSupply(), vault.MIN_SUPPLY());
        vault.redeem(vault.MIN_SUPPLY()); // full exit: allowed
        assertEq(vault.totalSupply(), 0);
        vm.stopPrank();
    }

    function test_DonationAttackNoLongerHurtsNextDepositor() public {
        // Attacker does the most they are now allowed to: leave exactly MIN_SUPPLY.
        vm.startPrank(attacker);
        uint256 shares = vault.deposit(1_000e6, 0);
        vault.redeem(shares - vault.MIN_SUPPLY());
        vm.stopPrank();

        // Donate 1,000 USDC directly to inflate NAV per share.
        vm.prank(owner);
        usdc.mint(address(vault), 1_000e6);

        vm.startPrank(victim);
        uint256 vShares = vault.deposit(1_900e6, 0);
        (uint256 usdcOut,) = vault.previewRedeem(vShares);
        vm.stopPrank();

        // Victim's loss is bounded by one share unit of value (< 1 USDC wei here).
        assertGe(usdcOut, 1_900e6 - 2);
    }
}
