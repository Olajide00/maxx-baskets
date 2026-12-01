// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";

/// @notice Baskets of baskets: a vault share token used as a constituent of
///         ANOTHER vault. This works today with zero special code — the child
///         vault's share is a plain ERC-20 and the oracle prices it at its
///         NAV. "mxMAG7TOP holding mxAI" is a deployment, not a feature branch.
/// @dev Oracle pricing rule for a basket-share leg:
///          priceUsd8(leg) = leg.navPerShareUsd6() * 100
///      (the vault's NAV convention is 6 decimals; the oracle's is 8).
contract BasketOfBasketsTest is Test {
    using Math for uint256;

    MockToken internal usdc;
    MockToken internal stockA; // $100.00
    StockPriceOracle internal oracle;
    BasketVault internal child; // mxCHILD = 1x stockA
    BasketVault internal parent; // mxTOP = 1x mxCHILD share

    address internal owner = makeAddr("vault-owner");
    address internal alice = makeAddr("alice");

    function setUp() public {
        vm.startPrank(owner);
        usdc = new MockToken("USD Coin", "USDC", 6, owner);
        stockA = new MockToken("Mock Tokenized Apple", "mAAPL", 6, owner);
        oracle = new StockPriceOracle(owner);
        oracle.setPrice(address(stockA), 100e8);

        // Child vault: single leg. Seed $5,000 + $1,500 of A (no idle USDC),
        // supply 6,500 shares at exactly $1.00 each.
        address[] memory toksA = new address[](1);
        toksA[0] = address(stockA);
        uint256[] memory wA = new uint256[](1);
        wA[0] = 10_000;
        child = new BasketVault(
            "MaxxBaskets: Child", "mxCHILD", address(usdc), address(oracle), toksA, wA, owner
        );
        stockA.mint(owner, 65e6);
        stockA.approve(address(child), type(uint256).max);
        child.seedBasket(address(stockA), 50e6);
        child.seedBasket(address(stockA), 15e6);
        child.setDepositFeeBps(0);
        assertEq(child.totalSupply(), 6_500e18);
        assertEq(child.navPerShareUsd6(), 1e6);

        // Parent vault: the child's SHARE TOKEN is the constituent. Price it
        // at its NAV: navPerShareUsd6 x 100 = 1e6 x 100 = 1e8 ($1.00/share).
        address[] memory toksP = new address[](1);
        toksP[0] = address(child);
        uint256[] memory wP = new uint256[](1);
        wP[0] = 10_000;
        parent = new BasketVault(
            "MaxxBaskets: Top", "mxTOP", address(usdc), address(oracle), toksP, wP, owner
        );
        oracle.setPrice(address(child), 1e8);
        parent.setDepositFeeBps(0);

        // Seed the parent with 1,500 child shares ($1,500 -> 1,500 mxTOP).
        child.approve(address(parent), type(uint256).max);
        parent.seedBasket(address(child), 1_500e18);
        vm.stopPrank();

        assertEq(parent.totalSupply(), 1_500e18);
        assertEq(parent.navPerShareUsd6(), 1e6);
        assertEq(usdc.balanceOf(address(parent)), 0, "seeded in kind: no idle cash");
    }

    function test_UserDepositsAndRedeemsThroughTwoLayers() public {
        // Alice buys mxTOP with USDC...
        vm.startPrank(owner);
        usdc.mint(alice, 500e6);
        vm.stopPrank();
        vm.startPrank(alice);
        usdc.approve(address(parent), type(uint256).max);
        parent.deposit(500e6, 0); // 500 mxTOP at $1.00
        assertEq(parent.balanceOf(alice), 500e18);

        // ...and redeems: 1/4 of the parent = 1/4 of its holdings
        // (375 mxCHILD + $125 of the idle USDC she added).
        parent.approve(address(parent), type(uint256).max);
        (uint256 usdcOut, uint256[] memory amounts) = parent.redeem(500e18);
        assertEq(usdcOut, 125e6);
        assertEq(amounts[0], 375e18, "3/4 of the child-share inventory stays");

        // The child shares redeem again into raw tokenized stock, atomically.
        child.approve(address(child), type(uint256).max);
        (, uint256[] memory amounts2) = child.redeem(375e18);
        // 375 / 6,500 of the 65 A tokens = 3.75 tokens.
        assertEq(amounts2[0], 3.75e6, "raw stock at the end of the chain");
        vm.stopPrank();
        assertEq(stockA.balanceOf(alice), 3.75e6);
    }

    function test_ChildNavMove_RipplesToParent() public {
        // stockA doubles: child NAV doubles...
        vm.prank(owner);
        oracle.setPrice(address(stockA), 200e8);
        assertEq(child.navPerShareUsd6(), 2e6, "$65k NAV / 6,500 shares");

        // ...and the parent re-prices its leg to the child's new NAV.
        vm.prank(owner);
        oracle.setPrice(address(child), 2e8); // navPerShareUsd6 x 100
        assertEq(parent.navPerShareUsd6(), 2e6, "parent NAV follows the child");
    }
}
