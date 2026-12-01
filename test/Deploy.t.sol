// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {FaucetUSDC} from "../src/mock/FaucetUSDC.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";

/// @notice Runs the deployment script in a test so mistakes show up before any testnet gas
///         is spent, then does a real deposit + redeem against the deployed demo vault.
contract DeployTest is Test {
    BasketVault internal vault;
    FaucetUSDC internal usdc;
    StockPriceOracle internal oracle;
    address internal alice = makeAddr("alice");

    function setUp() public {
        Deploy d = new Deploy();
        (vault, usdc, oracle) = d.run();
    }

    function test_DeploySeedsSevenStockBasket() public view {
        assertEq(vault.basketSize(), 7);
        // $1,000 of each of 7 stocks, minus a few wei of integer rounding.
        assertApproxEqAbs(vault.totalNavUsd6(), 7_000e6, 1_000);
        assertApproxEqAbs(vault.totalSupply(), 7_000e18, 1e16);
        (, uint256[] memory w) = vault.getBasket();
        uint256 sum;
        for (uint256 i = 0; i < w.length; ++i) {
            sum += w[i];
        }
        assertEq(sum, 10_000);
    }

    function test_FaucetThenDepositAndRedeem() public {
        vm.startPrank(alice);
        usdc.faucet();
        assertEq(usdc.balanceOf(alice), 10_000e6);

        usdc.approve(address(vault), type(uint256).max);
        uint256 shares = vault.deposit(1_000e6, 0);
        assertGt(shares, 0);
        assertEq(vault.balanceOf(alice), shares);

        // Redeem in kind: she gets a slice of every stock (and no idle USDC of her own back).
        vault.redeem(shares);
        assertEq(vault.balanceOf(alice), 0);
        vm.stopPrank();
    }
}
