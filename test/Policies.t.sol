// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {IPolicy} from "../src/policy/IPolicy.sol";
import {StaticPolicy} from "../src/policy/StaticPolicy.sol";
import {InverseVolPolicy} from "../src/policy/InverseVolPolicy.sol";
import {MomentumPolicy} from "../src/policy/MomentumPolicy.sol";

/// @notice Allocation policies: static, inverse-volatility and momentum.
contract PoliciesTest is Test {
    MockToken internal usdc;
    MockToken internal stockA; // $100 anchor
    MockToken internal stockB; // $50 anchor
    StockPriceOracle internal oracle;
    BasketVault internal vault;

    address internal owner = makeAddr("vault-owner");

    uint256 constant WINDOW = 3_600;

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
        vm.stopPrank();
    }

    function _setPrices(uint256 a8, uint256 b8) internal {
        vm.startPrank(owner);
        oracle.setPrice(address(stockA), a8);
        oracle.setPrice(address(stockB), b8);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- static

    function test_StaticPolicy_ReturnsStoredWeights() public {
        uint256[] memory w = new uint256[](2);
        w[0] = 7_000;
        w[1] = 3_000;
        StaticPolicy p = new StaticPolicy(w, owner);
        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0], 7_000);
        assertEq(got[1], 3_000);
    }

    function test_StaticPolicy_RejectsBadSum() public {
        uint256[] memory w = new uint256[](2);
        w[0] = 7_000;
        w[1] = 2_999;
        vm.expectRevert(StaticPolicy.BadWeightsSum.selector);
        new StaticPolicy(w, owner);
    }

    function test_StaticPolicy_LengthMustMatchBasket() public {
        uint256[] memory w1 = new uint256[](1);
        w1[0] = 10_000;
        StaticPolicy p = new StaticPolicy(w1, owner);
        vm.expectRevert(StaticPolicy.LengthMismatch.selector);
        p.targetWeightsBps(address(vault));
    }

    // ------------------------------------------------------------ inverse vol

    function test_InverseVol_FallbackEqualWeightsWithoutData() public {
        InverseVolPolicy p = new InverseVolPolicy(address(oracle), WINDOW, 3, 100, 4_000, owner);
        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0], 5_000, "no data -> equal weight");
        assertEq(got[1], 5_000);
    }

    function test_InverseVol_SteadierStockGetsBiggerWeight() public {
        // Clamps must fit a 2-leg basket (max x 2 >= 10_000).
        InverseVolPolicy p = new InverseVolPolicy(address(oracle), WINDOW, 2, 1_000, 9_000, owner);

        // Observation plan (window = 1h):
        //   obs1: seed anchors          A=100  B=50
        //   obs2: records return 0,0    A=100  B=55   (B +10%)
        //   obs3: records A 0%, B +9%   A=100  B=45   (B -18%)
        //   obs4: records A 0%, B -8%   A=100  B=55   (B +22%)
        // B swings hard, A stays flat -> A must win the allocation.
        _setPrices(100e8, 50e8);
        p.observe(address(vault));

        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 55e8);
        p.observe(address(vault));

        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 45e8);
        p.observe(address(vault));
        // minObservations = 2 reached; signal is live from here.

        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 55e8);
        p.observe(address(vault));

        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0] + got[1], 10_000, "sums to 10_000");
        assertGt(got[0], 5_000, "steady stock takes the majority");
        assertLt(got[1], 5_000, "volatile stock gets less");
        assertGe(got[0], 1_000);
        assertLe(got[0], 9_000);
    }

    function test_InverseVol_ClampsRespected() public {
        InverseVolPolicy p = new InverseVolPolicy(address(oracle), WINDOW, 2, 2_000, 6_000, owner);
        // A perfectly flat, B wildly moving: raw inverse-vol would give A ~100%,
        // the 6_000 bps cap must hold it down; B gets the residual spread.
        _setPrices(100e8, 50e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 60e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 40e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 60e8);
        p.observe(address(vault));

        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0] + got[1], 10_000);
        assertLe(got[0], 6_000, "cap respected");
        assertGe(got[1], 2_000, "floor respected");
        assertGt(got[0], got[1], "steady stock still dominant");
    }

    function test_InverseVol_IncompatibleClampsFallBackToEqual() public {
        // max 4_000 x 2 legs < 10_000: the clamps cannot represent the full
        // allocation, so the policy falls back to equal weights.
        InverseVolPolicy p = new InverseVolPolicy(address(oracle), WINDOW, 2, 2_000, 4_000, owner);
        _setPrices(100e8, 50e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 60e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 40e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(100e8, 60e8);
        p.observe(address(vault));

        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0], 5_000, "fallback to equal weights");
        assertEq(got[1], 5_000);
    }

    function test_InverseVol_BadClampsRejected() public {
        vm.expectRevert(InverseVolPolicy.BadClamps.selector);
        new InverseVolPolicy(address(oracle), WINDOW, 2, 400, 300, owner); // max < 313 floor
    }

    // -------------------------------------------------------------- momentum

    function test_Momentum_FallbackEqualWeightsWithoutData() public {
        MomentumPolicy p = new MomentumPolicy(address(oracle), WINDOW, 1, owner);
        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0], 5_000);
        assertEq(got[1], 5_000);
    }

    function test_Momentum_Top1_GoesToTheWinner() public {
        MomentumPolicy p = new MomentumPolicy(address(oracle), WINDOW, 1, owner);

        // obs1 anchors both legs; then A +10%, B -5%; obs2 rolls anchors to
        // the pre-move prices, so the live prices measure the move directly.
        _setPrices(100e8, 50e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(110e8, 47_50000000);
        p.observe(address(vault));

        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0], 10_000, "A (+10%) takes everything");
        assertEq(got[1], 0);
    }

    function test_Momentum_Top2_EqualSplit() public {
        MomentumPolicy p = new MomentumPolicy(address(oracle), WINDOW, 2, owner);
        _setPrices(100e8, 50e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(110e8, 47_50000000);
        p.observe(address(vault));

        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0], 5_000);
        assertEq(got[1], 5_000);
    }

    function test_Momentum_TopKCannotExceedBasket() public {
        MomentumPolicy p = new MomentumPolicy(address(oracle), WINDOW, 99, owner);
        _setPrices(100e8, 50e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(110e8, 47_50000000);
        p.observe(address(vault));
        uint256[] memory got = p.targetWeightsBps(address(vault));
        assertEq(got[0] + got[1], 10_000, "clamped to basket size, still sums");
    }

    function test_Momentum_Rotation() public {
        // The signature demo: the leadership ROTATES. First A wins, then B.
        MomentumPolicy p = new MomentumPolicy(address(oracle), WINDOW, 1, owner);
        _setPrices(100e8, 50e8);
        p.observe(address(vault));
        vm.warp(block.timestamp + WINDOW);
        _setPrices(110e8, 47_50000000); // A +10%, B -5%
        p.observe(address(vault));
        assertEq(p.targetWeightsBps(address(vault))[0], 10_000);

        // New window: B rallies hard, A dumps.
        vm.warp(block.timestamp + WINDOW);
        _setPrices(90e8, 60e8);
        p.observe(address(vault)); // anchors roll to the previous prices
        assertEq(p.targetWeightsBps(address(vault))[1], 10_000, "leadership rotated to B");
    }
}
