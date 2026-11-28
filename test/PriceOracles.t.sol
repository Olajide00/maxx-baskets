// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {MockAggregator} from "../src/mock/MockAggregator.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";

contract PriceOraclesTest is Test {
    StockPriceOracle internal mockOracle;
    ChainlinkPriceOracle internal cl;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    // The oracles never call the token, so plain addresses are enough here.
    address internal tok6 = makeAddr("tok6");
    address internal tok8 = makeAddr("tok8");
    address internal tok18 = makeAddr("tok18");

    function setUp() public {
        mockOracle = new StockPriceOracle(owner);
        cl = new ChainlinkPriceOracle(owner);
    }

    // ------------------------------------------------------- StockPriceOracle

    function test_MockOracleStampsUpdatedAt() public {
        vm.warp(1_000);
        vm.prank(owner);
        mockOracle.setPrice(tok8, 100e8);
        (uint256 p, uint256 ts) = mockOracle.getPriceData(tok8);
        assertEq(p, 100e8);
        assertEq(ts, 1_000);

        vm.warp(5_000);
        vm.prank(owner);
        mockOracle.setPrice(tok8, 101e8);
        (p, ts) = mockOracle.getPriceData(tok8);
        assertEq(p, 101e8);
        assertEq(ts, 5_000);
        assertEq(mockOracle.getPriceUsd8(tok8), 101e8);
    }

    function test_MockOracleRevertsOnUnpricedAndZero() public {
        vm.expectRevert(abi.encodeWithSelector(StockPriceOracle.UnpricedToken.selector, tok8));
        mockOracle.getPriceData(tok8);

        vm.expectRevert(abi.encodeWithSelector(StockPriceOracle.UnpricedToken.selector, tok8));
        mockOracle.getPriceUsd8(tok8);

        vm.prank(owner);
        vm.expectRevert(StockPriceOracle.ZeroPrice.selector);
        mockOracle.setPrice(tok8, 0);
    }

    function test_MockOracleOnlyOwnerSets() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        mockOracle.setPrice(tok8, 1e8);
    }

    // ----------------------------------------------------- ChainlinkPriceOracle

    function test_ChainlinkNormalisesAnyFeedDecimalsTo8() public {
        MockAggregator f8 = new MockAggregator(8, 275_50000000); // $275.50
        MockAggregator f6 = new MockAggregator(6, 275_500000); // $275.50
        MockAggregator f18 = new MockAggregator(18, 275_500000000000000000); // $275.50

        vm.startPrank(owner);
        cl.setFeed(tok8, address(f8));
        cl.setFeed(tok6, address(f6));
        cl.setFeed(tok18, address(f18));
        vm.stopPrank();

        assertEq(cl.getPriceUsd8(tok8), 275_50000000);
        assertEq(cl.getPriceUsd8(tok6), 275_50000000);
        assertEq(cl.getPriceUsd8(tok18), 275_50000000);
    }

    function test_ChainlinkReturnsFeedTimestamp() public {
        vm.warp(10_000);
        MockAggregator f = new MockAggregator(8, 100e8);
        vm.prank(owner);
        cl.setFeed(tok8, address(f));

        f.set(101e8, 9_000);
        (uint256 p, uint256 ts) = cl.getPriceData(tok8);
        assertEq(p, 101e8);
        assertEq(ts, 9_000);
    }

    function test_ChainlinkRejectsBadAnswers() public {
        MockAggregator f = new MockAggregator(8, 100e8);
        vm.prank(owner);
        cl.setFeed(tok8, address(f));

        f.set(0, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkPriceOracle.InvalidAnswer.selector, tok8, int256(0)));
        cl.getPriceData(tok8);

        f.set(-5, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkPriceOracle.InvalidAnswer.selector, tok8, int256(-5)));
        cl.getPriceData(tok8);

        f.set(100e8, 0); // incomplete round
        vm.expectRevert(abi.encodeWithSelector(ChainlinkPriceOracle.IncompleteRound.selector, tok8));
        cl.getPriceData(tok8);
    }

    function test_ChainlinkUnpricedAndAccessControl() public {
        vm.expectRevert(abi.encodeWithSelector(ChainlinkPriceOracle.UnpricedToken.selector, tok8));
        cl.getPriceData(tok8);

        MockAggregator f = new MockAggregator(8, 100e8);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        cl.setFeed(tok8, address(f));

        MockAggregator absurd = new MockAggregator(19, 1);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkPriceOracle.InvalidFeed.selector, address(absurd)));
        cl.setFeed(tok8, address(absurd));
    }

    // ------------------------------------------------- vault + Chainlink adapter

    function test_VaultStalenessBoundWorksWithChainlinkAdapter() public {
        MockToken usdc = new MockToken("USD Coin", "USDC", 6, owner);
        MockToken stock = new MockToken("Mock stock", "mSTK", 6, owner);
        MockAggregator feed = new MockAggregator(8, 100e8);

        vm.prank(owner);
        cl.setFeed(address(stock), address(feed));

        address[] memory toks = new address[](1);
        toks[0] = address(stock);
        uint256[] memory w = new uint256[](1);
        w[0] = 10_000;
        BasketVault vault = new BasketVault("v", "v", address(usdc), address(cl), toks, w, owner);

        vm.startPrank(owner);
        vault.setDepositFeeBps(0);
        vault.setMaxPriceAge(1 days);
        stock.mint(owner, 100e6); // 100 tokens @ $100 = $10,000
        stock.approve(address(vault), type(uint256).max);
        vault.seedBasket(address(stock), 100e6);
        usdc.mint(alice, 1_000e6);
        vm.stopPrank();

        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);

        // Feed goes quiet for 2 days (e.g. dead feed): USDC deposit is refused.
        uint256 t0 = block.timestamp;
        vm.warp(t0 + 2 days);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.StalePrice.selector, 2 days, 1 days));
        vault.deposit(1_000e6, 0);

        // Feed publishes again: deposit goes through at the fresh price.
        feed.set(100e8, block.timestamp);
        vm.prank(alice);
        uint256 shares = vault.deposit(1_000e6, 0);
        assertEq(shares, 1_000e18);
    }
}
