// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {MockSwapRouter} from "../src/router/MockSwapRouter.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketZapper} from "../src/zap/BasketZapper.sol";

/// @notice Zapper integration tests: one-click any-token in / any-token out.
contract ZapperTest is Test {
    using Math for uint256;

    MockToken internal usdc;
    MockToken internal stockA; // $100.00
    MockToken internal stockB; // $50.00
    StockPriceOracle internal oracle;
    MockSwapRouter internal router;
    BasketVault internal vault;
    BasketZapper internal zapper;

    address internal owner = makeAddr("vault-owner");
    address internal alice = makeAddr("alice");
    address internal feeTaker = makeAddr("fee-taker");

    uint256 constant A_PRICE = 100e8;
    uint256 constant B_PRICE = 50e8;
    uint256 constant SEED_A = 100e6;
    uint256 constant SEED_B = 200e6;

    function setUp() public {
        vm.startPrank(owner);
        usdc = new MockToken("USD Coin", "USDC", 6, owner);
        stockA = new MockToken("Mock Tokenized Apple", "mAAPL", 6, owner);
        stockB = new MockToken("Mock Tokenized Microsoft", "mMSFT", 6, owner);
        oracle = new StockPriceOracle(owner);
        oracle.setPrice(address(stockA), A_PRICE);
        oracle.setPrice(address(stockB), B_PRICE);

        router = new MockSwapRouter(owner);
        router.setPrice(address(stockA), 100e6);
        router.setPrice(address(stockB), 50e6);
        router.setPrice(address(usdc), 1e6);
        usdc.mint(address(router), 100_000_000e6);
        stockA.mint(address(router), 1_000_000e6);
        stockB.mint(address(router), 1_000_000e6);

        (address[] memory toks, uint256[] memory w) = _basket(address(stockA), address(stockB));
        vault = new BasketVault(
            "MaxxBaskets: Test Index", "mxTEST", address(usdc), address(oracle), toks, w, owner
        );
        stockA.mint(owner, SEED_A);
        stockB.mint(owner, SEED_B);
        stockA.approve(address(vault), type(uint256).max);
        stockB.approve(address(vault), type(uint256).max);
        vault.seedBasket(address(stockA), SEED_A);
        vault.seedBasket(address(stockB), SEED_B);
        vault.setDepositFeeBps(0);

        zapper = new BasketZapper(address(router), address(oracle), owner, 100 /*slippage*/, 300 /*deviation*/);
        vm.stopPrank();

        // Alice brings USDC and stockB; approves everything once.
        vm.startPrank(owner);
        usdc.mint(alice, 10_000e6);
        stockB.mint(alice, 1_000e6);
        vm.stopPrank();
        vm.startPrank(alice);
        usdc.approve(address(zapper), type(uint256).max);
        stockB.approve(address(zapper), type(uint256).max);
        vault.approve(address(zapper), type(uint256).max);
        vm.stopPrank();
    }

    function _basket(address a, address b)
        internal
        pure
        returns (address[] memory toks, uint256[] memory w)
    {
        toks = new address[](2);
        toks[0] = a;
        toks[1] = b;
        w = new uint256[](2);
        w[0] = 5_000;
        w[1] = 5_000;
    }

    // ----------------------------------------------------------------- zapIn

    function test_ZapIn_WithUsdc_MintsAtNav() public {
        vm.prank(alice);
        uint256 shares = zapper.zapIn(address(vault), address(usdc), 1_000e6, 0);
        assertEq(shares, 1_000e18); // $1,000 at the $1.00 anchor
        assertEq(vault.balanceOf(alice), shares);
    }

    function test_ZapIn_WithAnyToken_SwapsThenMints() public {
        // 100 B ($5,000) -> USDC -> 5,000 shares.
        vm.prank(alice);
        uint256 shares = zapper.zapIn(address(vault), address(stockB), 100e6, 4_900e18);
        assertEq(shares, 5_000e18);
        assertEq(stockB.balanceOf(alice), 900e6);
        // No dust left in the zapper.
        assertEq(usdc.balanceOf(address(zapper)), 0);
        assertEq(stockB.balanceOf(address(zapper)), 0);
    }

    function test_ZapIn_MinSharesOutEnforced() public {
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(BasketVault.SlippageExceeded.selector, uint256(5_000e18), uint256(5_001e18))
        );
        zapper.zapIn(address(vault), address(stockB), 100e6, 5_001e18);
    }

    function test_ZapIn_VaultRailsStillApply() public {
        // Pausing USDC deposits blocks the zapper too (it mints via vault.deposit).
        vm.startPrank(owner);
        vault.setUsdcDepositsPaused(true);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(BasketVault.UsdcDepositsPaused.selector);
        zapper.zapIn(address(vault), address(usdc), 1_000e6, 0);
    }

    function test_ZapIn_DeviationBreakerProtectsTheUser() public {
        // Router price collapses to $25 while the oracle still says $50:
        // the user would buy USDC at 2x the real value; the breaker refuses.
        vm.startPrank(owner);
        router.setPrice(address(stockB), 25e6);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                BasketZapper.DeviationTooWide.selector,
                address(stockB),
                uint256(25e8),
                uint256(50e8),
                uint256(300)
            )
        );
        zapper.zapIn(address(vault), address(stockB), 100e6, 0);
    }

    // ---------------------------------------------------------------- zapOut

    function test_ZapOut_ToUsdc_ConservesValue() public {
        vm.prank(alice);
        uint256 shares = zapper.zapIn(address(vault), address(usdc), 1_000e6, 0);

        vm.prank(alice);
        uint256 got = zapper.zapOut(address(vault), shares, address(usdc), 0);
        // NAV per share is $1.00 and the router trades at oracle prices, so
        // the round trip returns the full $1,000 (no fees anywhere).
        assertApproxEqAbs(got, 1_000e6, 1_000, "value conserved within dust");
        assertEq(vault.balanceOf(alice), 0);
        assertEq(usdc.balanceOf(address(zapper)), 0);
    }

    function test_ZapOut_ToAnyToken() public {
        vm.prank(alice);
        uint256 shares = zapper.zapIn(address(vault), address(usdc), 1_000e6, 0);

        vm.prank(alice);
        uint256 got = zapper.zapOut(address(vault), shares, address(stockB), 0);
        assertApproxEqAbs(got, 20e6, 1_000, "$1,000 of B at $50 = 20 tokens");
    }

    function test_ZapOut_MinTokenOutEnforced() public {
        vm.prank(alice);
        uint256 shares = zapper.zapIn(address(vault), address(usdc), 1_000e6, 0);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(BasketZapper.SlippageExceeded.selector, uint256(999_999_897), uint256(1_001e6))
        );
        zapper.zapOut(address(vault), shares, address(usdc), 1_001e6);
    }

    function test_ZapOut_DeviationBreakerProtectsTheUser() public {
        vm.prank(alice);
        uint256 shares = zapper.zapIn(address(vault), address(usdc), 1_000e6, 0);

        // Router prices A at $130 while the oracle says $100: selling into
        // that market would hand the vault's inventory away below oracle
        // value... actually the user would get MORE; either way, a 30% gap
        // means the feed and the market disagree, so the breaker stops it.
        vm.startPrank(owner);
        router.setPrice(address(stockA), 130e6);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                BasketZapper.DeviationTooWide.selector,
                address(stockA),
                uint256(1.3e10),
                uint256(1e10),
                uint256(300)
            )
        );
        zapper.zapOut(address(vault), shares, address(usdc), 0);
    }

    function test_ZapOut_ChargesOptionalFee() public {
        vm.prank(alice);
        uint256 shares = zapper.zapIn(address(vault), address(usdc), 1_000e6, 0);

        vm.startPrank(owner);
        zapper.setParams(100, 300, 50 /* 0.5% */, feeTaker);
        vm.stopPrank();

        vm.prank(alice);
        uint256 got = zapper.zapOut(address(vault), shares, address(usdc), 0);
        assertApproxEqAbs(got, 995e6, 5_000, "0.5% fee taken from output");
        assertApproxEqAbs(IERC20(address(usdc)).balanceOf(feeTaker), 5e6, 5_000, "fee recipient paid");
    }

    function test_Zap_ZeroAmountReverts() public {
        vm.prank(alice);
        vm.expectRevert(BasketZapper.ZeroAmount.selector);
        zapper.zapIn(address(vault), address(usdc), 0, 0);
        vm.expectRevert(BasketZapper.ZeroAmount.selector);
        zapper.zapOut(address(vault), 0, address(usdc), 0);
    }
}
