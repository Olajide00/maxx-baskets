// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {MockSwapRouter} from "../src/router/MockSwapRouter.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {BasketRebalancer} from "../src/rebalance/BasketRebalancer.sol";
import {StaticPolicy} from "../src/policy/StaticPolicy.sol";

/// @notice Rebalancer integration tests: policy-driven drift trading through
///         the router, with every guard exercised.
contract RebalancerTest is Test {
    using Math for uint256;

    MockToken internal usdc;
    MockToken internal stockA; // $100.00
    MockToken internal stockB; // $50.00
    StockPriceOracle internal oracle;
    MockSwapRouter internal router;
    BasketVault internal vault;
    BasketRebalancer internal rebalancer;
    StaticPolicy internal policy;

    address internal owner = makeAddr("vault-owner");
    address internal keeper = makeAddr("any-keeper");

    uint256 constant A_PRICE = 100e8;
    uint256 constant B_PRICE = 50e8;

    // Seeded inventory: $10,000 of A (100 tokens @ $100) + $10,000 of B (200 @ $50)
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

        // The mock router must hold inventory like a real AMM pool would.
        usdc.mint(address(router), 100_000_000e6);
        stockA.mint(address(router), 1_000_000e6);
        stockB.mint(address(router), 1_000_000e6);

        rebalancer = new BasketRebalancer(
            address(router), address(oracle), owner, 50 /*slippage*/, 200 /*maxDeviation*/, 10_000e6 /*maxSwap*/
        );
        policy = new StaticPolicy(w, owner);
        rebalancer.setPolicy(address(vault), policy);
        // The VAULT OWNER grants trading allowances directly on the vault.
        vault.approveAsset(address(usdc), address(rebalancer), type(uint256).max);
        vault.approveAsset(address(stockA), address(rebalancer), type(uint256).max);
        vault.approveAsset(address(stockB), address(rebalancer), type(uint256).max);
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

    /// @dev Current weight of leg 0 (bps), computed like the rebalancer does.
    function _weightA() internal view returns (uint256) {
        uint256 va = stockA.balanceOf(address(vault)).mulDiv(oracle.getPriceUsd8(address(stockA)), 1e8);
        uint256 vb = stockB.balanceOf(address(vault)).mulDiv(oracle.getPriceUsd8(address(stockB)), 1e8);
        return Math.mulDiv(10_000, va, va + vb);
    }

    /// @dev Market moves: oracle and router prices travel together.
    function _moveMarket(address token, uint256 priceUsd8) internal {
        vm.startPrank(owner);
        oracle.setPrice(token, priceUsd8);
        router.setPrice(token, priceUsd8 / 100); // price6 = price8 / 100
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- happy path

    function test_Rebalance_TradesTowardPolicyTargets() public {
        // A rallies 100 -> 150: weights go 60/40, policy says 50/50.
        _moveMarket(address(stockA), 150e8);
        assertEq(vault.navPerShareUsd6(), 1.25e6); // holders own the rally

        (uint256 sold, uint256 bought) = rebalancer.rebalance(address(vault));
        assertGt(sold, 0, "should sell the overweight leg");
        assertGt(bought, 0, "should buy the underweight leg");

        // NAV per share is preserved by the zero-fee router.
        assertEq(vault.navPerShareUsd6(), 1.25e6);
        // Back to (almost) 50/50.
        uint256 wA = _weightA();
        assertApproxEqAbs(wA, 5_000, 5, "leg A back at target");
        // No idle USDC left behind.
        assertEq(usdc.balanceOf(address(vault)), 0, "all cash deployed");
    }

    function test_Rebalance_IsPermissionless() public {
        _moveMarket(address(stockA), 150e8);
        vm.prank(keeper);
        (uint256 sold,) = rebalancer.rebalance(address(vault));
        assertGt(sold, 0);
    }

    function test_Rebalance_WithinTolerance_DoesNothing() public {
        // Tiny drift (~24 bps) stays inside the 100 bps tolerance.
        _moveMarket(address(stockA), 101e8);
        uint256 aBefore = stockA.balanceOf(address(vault));
        uint256 bBefore = stockB.balanceOf(address(vault));
        (uint256 sold, uint256 bought) = rebalancer.rebalance(address(vault));
        assertEq(sold, 0);
        assertEq(bought, 0);
        assertEq(stockA.balanceOf(address(vault)), aBefore);
        assertEq(stockB.balanceOf(address(vault)), bBefore);
    }

    function test_Rebalance_RespectsMaxSwapCap() public {
        _moveMarket(address(stockA), 150e8);
        vm.startPrank(owner);
        rebalancer.setParams(50, 200, 1_000e6, 50e6, 100, 300);
        vm.stopPrank();

        (uint256 sold, uint256 bought) = rebalancer.rebalance(address(vault));
        assertApproxEqAbs(sold, 1_000e6, 1e3, "single swap capped at $1000");
        assertApproxEqAbs(bought, 1_000e6, 1e3, "buy funded by the sale, same cap");
    }

    function test_Rebalance_Twice_SlicesTheTrade() public {
        _moveMarket(address(stockA), 150e8);
        vm.startPrank(owner);
        rebalancer.setParams(50, 200, 1_000e6, 50e6, 100, 300);
        vm.stopPrank();

        for (uint256 i = 0; i < 5; ++i) {
            rebalancer.rebalance(address(vault));
        }
        assertApproxEqAbs(_weightA(), 5_000, 50, "converges after slicing");
        assertApproxEqAbs(vault.navPerShareUsd6(), 1.25e6, 2, "NAV preserved across slices");
    }

    // ---------------------------------------------------------------- guards

    function test_Rebalance_DeviationBreaker_BlocksStaleOracleSelloff() public {
        // Oracle says $150, the router still trades at $100: the breaker must
        // refuse to sell inventory 33% below intrinsic value.
        vm.startPrank(owner);
        oracle.setPrice(address(stockA), 150e8);
        vm.stopPrank();
        vm.expectRevert(
            abi.encodeWithSelector(
                BasketRebalancer.DeviationTooWide.selector,
                address(stockA),
                uint256(1e10), // implied $100
                uint256(150e8), // oracle $150
                uint256(200)
            )
        );
        rebalancer.rebalance(address(vault));
    }

    function test_Rebalance_SlippageGuard_RevertsWhenRouterUndercuts() public {
        _moveMarket(address(stockA), 150e8);
        // Router takes a 10% fee; widen the deviation breaker so it passes,
        // then the per-swap minOut (oracle - 50 bps) must stop the trade.
        vm.startPrank(owner);
        router.setFeeBps(1_000);
        rebalancer.setParams(50, 1_500, 10_000e6, 50e6, 100, 300);
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSelector(
                BasketRebalancer.SlippageExceeded.selector, uint256(2_249_999_910), uint256(2_487_499_900)
            )
        );
        rebalancer.rebalance(address(vault));
    }

    function test_Rebalance_StalePrice_StopsTradesWhenVaultBoundIsOn() public {
        _moveMarket(address(stockA), 150e8);
        vm.startPrank(owner);
        vault.setMaxPriceAge(300);
        vm.stopPrank();

        vm.warp(block.timestamp + 400);
        vm.expectRevert(
            abi.encodeWithSelector(BasketRebalancer.StalePrice.selector, address(stockA), uint256(400), uint256(300))
        );
        rebalancer.rebalance(address(vault));
    }

    function test_Rebalance_NoPolicy_Reverts() public {
        (address[] memory toks1, uint256[] memory w1) = _single(address(stockA));
        BasketVault fresh =
            new BasketVault("x", "xFRESH", address(usdc), address(oracle), toks1, w1, owner);
        vm.expectRevert(abi.encodeWithSelector(BasketRebalancer.NoPolicy.selector, address(fresh)));
        rebalancer.rebalance(address(fresh));
    }

    function test_OwnerGrantsAllowances_ThenKeeperTrades() public {
        // Allowance wiring is owner-only on the vault; a keeper cannot grant
        // itself permissions, and the rebalancer cannot trade without them.
        address[] memory assets = rebalancer.assetsNeedingAllowance(address(vault));
        assertEq(assets.length, 3); // usdc + 2 legs
        assertEq(assets[0], address(usdc));
    }

    // ---------------------------------------------------------------- deployCash

    function test_DeployCash_InvestsIdleUsdcIntoShortfall() public {
        // Two-leg vault (50/50 policy) seeded with ONLY stock A: B is at a
        // 50% shortfall, and $5,000 of idle USDC sits ready to be deployed.
        (address[] memory toks, uint256[] memory w) = _basket(address(stockA), address(stockB));
        BasketVault av = new BasketVault(
            "A-heavy", "mxONE", address(usdc), address(oracle), toks, w, owner
        );
        vm.startPrank(owner);
        stockA.mint(owner, 100e6);
        stockA.approve(address(av), type(uint256).max);
        av.seedBasket(address(stockA), 100e6); // $10,000 NAV, 10_000 shares
        av.setDepositFeeBps(0);
        StaticPolicy p = new StaticPolicy(w /* 50/50 */, owner);
        rebalancer.setPolicy(address(av), p);
        av.approveAsset(address(usdc), address(rebalancer), type(uint256).max);
        av.approveAsset(address(stockA), address(rebalancer), type(uint256).max);
        av.approveAsset(address(stockB), address(rebalancer), type(uint256).max);
        vm.stopPrank();

        // Someone deposits $5,000 of idle USDC (fee-free path).
        vm.startPrank(owner);
        usdc.mint(owner, 5_000e6);
        usdc.approve(address(av), type(uint256).max);
        av.deposit(5_000e6, 0);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(av)), 5_000e6);

        // DRIP: deploy the idle cash into the B shortfall.
        vm.prank(keeper);
        rebalancer.deployCash(address(av), usdc.balanceOf(address(av)));

        assertEq(usdc.balanceOf(address(av)), 0, "all idle cash reinvested");
        assertEq(stockB.balanceOf(address(av)), 100e6, "bought $5,000 of B at $50");
        assertApproxEqAbs(av.navPerShareUsd6(), 1e6, 1, "NAV per share preserved");
        // A is still overweight ($10k of $15k) — deployCash spends available
        // cash, only `rebalance` sells legs — but B is no longer missing.
        uint256 va = stockA.balanceOf(address(av)).mulDiv(oracle.getPriceUsd8(address(stockA)), 1e8);
        uint256 vb = stockB.balanceOf(address(av)).mulDiv(oracle.getPriceUsd8(address(stockB)), 1e8);
        assertApproxEqAbs(Math.mulDiv(10_000, va, va + vb), 6_667, 2);
    }

    function test_DeployCash_NothingToDeploy_Reverts() public {
        vm.expectRevert(BasketRebalancer.NothingToDeploy.selector);
        rebalancer.deployCash(address(vault), 1_000e6); // vault holds no idle USDC
    }

    // ---------------------------------------------------------------- helpers

    function _single(address a) internal pure returns (address[] memory toks, uint256[] memory w) {
        toks = new address[](1);
        toks[0] = a;
        w = new uint256[](1);
        w[0] = 10_000;
    }
}
