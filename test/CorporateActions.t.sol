// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {CorporateActions} from "../src/actions/CorporateActions.sol";

/// @notice Split handling: two-phase announce/confirm with a NAV-continuity
///         proof that anyone can run.
contract CorporateActionsTest is Test {
    MockToken internal usdc;
    MockToken internal stockA; // $100.00
    MockToken internal stockB; // $50.00
    StockPriceOracle internal oracle;
    BasketVault internal vault;
    CorporateActions internal actions;

    address internal owner = makeAddr("vault-owner");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        vm.startPrank(owner);
        usdc = new MockToken("USD Coin", "USDC", 6, owner);
        stockA = new MockToken("Mock Tokenized Apple", "mAAPL", 6, owner);
        stockB = new MockToken("Mock Tokenized Microsoft", "mMSFT", 6, owner);
        oracle = new StockPriceOracle(owner);
        oracle.setPrice(address(stockA), 100e8);
        oracle.setPrice(address(stockB), 50e8);

        address[] memory toks = new address[](2);
        toks[0] = address(stockA);
        toks[1] = address(stockB);
        uint256[] memory w = new uint256[](2);
        w[0] = 5_000;
        w[1] = 5_000;
        vault = new BasketVault(
            "MaxxBaskets: Test Index", "mxTEST", address(usdc), address(oracle), toks, w, owner
        );

        // $10,000 of A + $10,000 of B -> 20,000 shares at $1.00
        stockA.mint(owner, 100e6);
        stockB.mint(owner, 200e6);
        stockA.approve(address(vault), type(uint256).max);
        stockB.approve(address(vault), type(uint256).max);
        vault.seedBasket(address(stockA), 100e6);
        vault.seedBasket(address(stockB), 200e6);

        actions = new CorporateActions(address(vault), address(oracle), owner);
        vm.stopPrank();
        assertEq(vault.navPerShareUsd6(), 1e6);
    }

    function test_ForwardSplit_2to1_NavContinuous() public {
        vm.prank(owner);
        actions.announceSplit(address(stockA), 2, 1);

        // Issuer side: every holder doubles their A balance.
        vm.prank(owner);
        stockA.mint(address(vault), 100e6); // vault: 100e6 -> 200e6 A
        // Oracle side: the oracle owner sets the new price directly.
        vm.prank(owner);
        oracle.setPrice(address(stockA), 50e8);

        // Phase 2 is permissionless: anyone can run the proof.
        vm.prank(stranger);
        actions.confirmSplit(address(stockA));

        assertEq(vault.navPerShareUsd6(), 1e6, "NAV per share unmoved by the split");
        // Intent cleared after confirmation.
        (, , , , , bool stillActive) = actions.splits(address(stockA));
        assertFalse(stillActive);
    }

    function test_ReverseSplit_1to2_NavContinuous() public {
        vm.prank(owner);
        actions.announceSplit(address(stockA), 1, 2);

        // Issuer side: holders give up half their A balance (1:2 reverse).
        vm.prank(owner);
        stockA.burn(address(vault), 50e6); // vault: 100e6 -> 50e6 A
        vm.prank(owner);
        oracle.setPrice(address(stockA), 200e8);

        actions.confirmSplit(address(stockA)); // permissionless
        assertEq(vault.navPerShareUsd6(), 1e6, "NAV per share unmoved by the split");
    }

    function test_BrokenSplit_NavDiscontinuity_Reverts() public {
        // The price is halved but the issuer never adjusted balances: NAV per
        // share would drop ~25% and the proof must refuse to bless it.
        vm.prank(owner);
        actions.announceSplit(address(stockA), 2, 1);
        vm.prank(owner);
        oracle.setPrice(address(stockA), 50e8);

        vm.expectRevert(
            abi.encodeWithSelector(
                CorporateActions.NavDiscontinuity.selector, uint256(1e6), uint256(750_000), uint256(50)
            )
        );
        actions.confirmSplit(address(stockA));
    }

    function test_WrongPrice_PriceMismatch_Reverts() public {
        vm.prank(owner);
        actions.announceSplit(address(stockA), 2, 1);
        vm.prank(owner);
        stockA.mint(address(vault), 100e6);
        // Owner fat-fingers $55 instead of $50.
        vm.prank(owner);
        oracle.setPrice(address(stockA), 55e8);

        vm.expectRevert(
            abi.encodeWithSelector(
                CorporateActions.PriceMismatch.selector, uint256(50e8), uint256(55e8)
            )
        );
        actions.confirmSplit(address(stockA));

        // Cancel the botched intent: nothing was proven, nothing applied.
        vm.prank(owner);
        actions.cancelSplit(address(stockA));
        (, , , , , bool stillActive) = actions.splits(address(stockA));
        assertFalse(stillActive, "intent cleared by cancel");
        // NAV per share is untouched by the whole affair (price restored).
        vm.prank(owner);
        oracle.setPrice(address(stockA), 100e8);
        assertEq(vault.navPerShareUsd6(), 1.5e6, "only the honest market move is in the NAV");
    }

    function test_Announce_OnlyVaultOwner() public {
        vm.prank(stranger);
        vm.expectRevert(CorporateActions.NotVaultOwner.selector);
        actions.announceSplit(address(stockA), 2, 1);
    }

    function test_ConfirmWithoutAnnouncement_Reverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(CorporateActions.NoActiveSplit.selector, address(stockA))
        );
        actions.confirmSplit(address(stockA));
    }

    function test_BadRatios_Revert() public {
        vm.prank(owner);
        vm.expectRevert(CorporateActions.BadSplitRatios.selector);
        actions.announceSplit(address(stockA), 0, 1);
        vm.prank(owner);
        vm.expectRevert(CorporateActions.BadSplitRatios.selector);
        actions.announceSplit(address(stockA), 2, 0);
    }

    function test_ThreeToOneSplit_WithOddPrice() public {
        // Odd pre-split price 100.5, announced as such.
        vm.startPrank(owner);
        oracle.setPrice(address(stockA), 100_50000000);
        actions.announceSplit(address(stockA), 3, 1);
        stockA.mint(address(vault), 200e6); // 100e6 -> 300e6
        oracle.setPrice(address(stockA), 33_50000000); // 100.5 / 3
        actions.confirmSplit(address(stockA));
        vm.stopPrank();

        assertEq(oracle.getPriceUsd8(address(stockA)), 33_50000000);
        // NAV $20,050 over 20,000 shares = $1.0025: rounding dust, absorbed.
        assertApproxEqAbs(vault.navPerShareUsd6(), 1e6, 3_000, "NAV continuous within dust");
    }
}
