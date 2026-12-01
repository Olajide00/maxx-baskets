// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {MockBlocklistToken} from "../src/mock/MockBlocklistToken.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";

contract BasketVaultTest is Test {
    using Math for uint256;

    MockToken internal usdc;
    MockToken internal stockA; // $100.00
    MockToken internal stockB; // $50.00
    StockPriceOracle internal oracle;
    BasketVault internal vault;

    address internal owner = makeAddr("vault-owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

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

        // The default fee is 100 bps. Most tests below keep the original 1:1 arithmetic,
        // so switch it off here; the fee has its own tests.
        vault.setDepositFeeBps(0);

        usdc.mint(alice, 10_000e6);
        usdc.mint(bob, 10_000e6);
        vm.stopPrank();

        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(bob);
        usdc.approve(address(vault), type(uint256).max);
    }

    // ---------------------------------------------------------------- helpers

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

    function _single(address a) internal pure returns (address[] memory toks, uint256[] memory w) {
        toks = new address[](1);
        toks[0] = a;
        w = new uint256[](1);
        w[0] = 10_000;
    }

    /// @dev Mint stocks to `who` and approve the vault. Call with no prank active.
    function _giveStocks(address who, uint256 amountA, uint256 amountB) internal {
        vm.startPrank(owner);
        stockA.mint(who, amountA);
        stockB.mint(who, amountB);
        vm.stopPrank();
        vm.startPrank(who);
        stockA.approve(address(vault), type(uint256).max);
        stockB.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev Value of a payout in USDC-6 at the given (real market) prices; 6-dec stocks.
    function _valueAt(uint256 usdcOut, uint256[] memory amounts, uint256 pricA8, uint256 priceB8)
        internal
        pure
        returns (uint256)
    {
        return usdcOut + amounts[0].mulDiv(pricA8, 1e8) + amounts[1].mulDiv(priceB8, 1e8);
    }

    /// @dev Attacker (bob) deposits $10,000 USDC at oracle NAV and redeems everything in
    ///      kind in the same block, then values the payout at the REAL market prices.
    function _roundTripAtRealPrices(uint256 realA8, uint256 realB8) internal returns (uint256) {
        vm.startPrank(bob);
        uint256 shares = vault.deposit(10_000e6, 0);
        (uint256 u, uint256[] memory a) = vault.redeem(shares);
        vm.stopPrank();
        return _valueAt(u, a, realA8, realB8);
    }

    // ------------------------------------------------------------- metadata

    function test_MetadataAndBasket() public view {
        assertEq(vault.name(), "MaxxBaskets: Test Index");
        assertEq(vault.symbol(), "mxTEST");
        assertEq(vault.decimals(), 18);
        assertEq(vault.basketSize(), 2);
        (address[] memory toks, uint256[] memory w) = vault.getBasket();
        assertEq(toks[0], address(stockA));
        assertEq(toks[1], address(stockB));
        assertEq(w[0], 5_000);
        assertEq(w[1], 5_000);
    }

    function test_DefaultRiskParameters() public {
        (address[] memory toks, uint256[] memory w) = _basket(address(stockA), address(stockB));
        BasketVault fresh =
            new BasketVault("x", "x", address(usdc), address(oracle), toks, w, owner);
        assertEq(fresh.depositFeeBps(), 100);
        assertEq(fresh.maxPriceAge(), 0);
        assertFalse(fresh.usdcDepositsPaused());
    }

    // --------------------------------------------------------- constructor

    function test_ConstructorRejectsBadInputs() public {
        // bad weights
        (address[] memory toks, uint256[] memory w) = _basket(address(stockA), address(stockB));
        w[1] = 4_999;
        vm.expectRevert(BasketVault.BadWeightsSum.selector);
        new BasketVault("x", "x", address(usdc), address(oracle), toks, w, owner);

        // length mismatch
        uint256[] memory w3 = new uint256[](3);
        vm.expectRevert(BasketVault.LengthMismatch.selector);
        new BasketVault("x", "x", address(usdc), address(oracle), toks, w3, owner);

        // empty basket
        address[] memory none = new address[](0);
        uint256[] memory w0 = new uint256[](0);
        vm.expectRevert(BasketVault.EmptyBasket.selector);
        new BasketVault("x", "x", address(usdc), address(oracle), none, w0, owner);
    }

    function test_ConstructorRejectsDuplicateAndUsdcConstituents() public {
        (address[] memory dup, uint256[] memory w) = _basket(address(stockA), address(stockA));
        vm.expectRevert(abi.encodeWithSelector(BasketVault.DuplicateToken.selector, address(stockA)));
        new BasketVault("x", "x", address(usdc), address(oracle), dup, w, owner);

        (address[] memory withUsdc, uint256[] memory w2) = _basket(address(stockA), address(usdc));
        vm.expectRevert(abi.encodeWithSelector(BasketVault.BadToken.selector, address(usdc)));
        new BasketVault("x", "x", address(usdc), address(oracle), withUsdc, w2, owner);
    }

    function test_ConstructorRejectsNonSixDecimalUsdcAndAbsurdTokenDecimals() public {
        MockToken badUsdc = new MockToken("Bad USD", "bUSD", 18, owner);
        (address[] memory toks, uint256[] memory w) = _basket(address(stockA), address(stockB));
        vm.expectRevert(BasketVault.UsdcNotSixDecimals.selector);
        new BasketVault("x", "x", address(badUsdc), address(oracle), toks, w, owner);

        MockToken weird = new MockToken("Weird", "wrd", 31, owner);
        (address[] memory one, uint256[] memory w1) = _single(address(weird));
        vm.expectRevert(abi.encodeWithSelector(BasketVault.BadDecimals.selector, address(weird), uint8(31)));
        new BasketVault("x", "x", address(usdc), address(oracle), one, w1, owner);
    }

    // ------------------------------------------------------------------ NAV

    function test_SeedAnchorsOneDollarPerShare() public view {
        // Seeding is in-kind: owner received shares worth exactly what they put in.
        assertEq(vault.balanceOf(owner), 20_000e18);
        assertEq(vault.totalNavUsd6(), 20_000e6);
        assertEq(vault.navPerShareUsd6(), 1e6);
    }

    function test_EmptyVaultAnchorsAtDollar() public {
        (address[] memory toks, uint256[] memory w) = _single(address(stockA));
        BasketVault empty = new BasketVault(
            "MaxxBaskets: Empty", "mxEMPTY", address(usdc), address(oracle), toks, w, owner
        );
        vm.prank(owner);
        empty.setDepositFeeBps(0);

        assertEq(empty.navPerShareUsd6(), 1e6);
        assertEq(empty.totalNavUsd6(), 0);

        // Deposit into an empty vault: perfect 1:1 round trip (no inventory to dilute).
        vm.startPrank(alice);
        usdc.approve(address(empty), type(uint256).max);
        uint256 shares = empty.deposit(100e6, 0);
        assertEq(shares, 100e18);
        assertEq(empty.navPerShareUsd6(), 1e6);
        (uint256 usdcOut, uint256[] memory amounts) = empty.redeem(100e18);
        vm.stopPrank();

        assertEq(usdcOut, 100e6);
        assertEq(amounts[0], 0);
        assertEq(usdc.balanceOf(alice), 10_000e6);
    }

    /// @dev Regression test for the decimals bug: the old vault assumed 6-decimal tokens,
    ///      so an 18-decimal stock overstated NAV by 1e12 and a $1,000 deposit redeemed ~$0.
    function test_EighteenDecimalConstituentIsValuedCorrectly() public {
        MockToken big = new MockToken("Mock 18-dec stock", "m18", 18, owner);
        vm.prank(owner);
        oracle.setPrice(address(big), 100e8);

        (address[] memory toks, uint256[] memory w) = _single(address(big));
        BasketVault v18 =
            new BasketVault("MaxxBaskets: 18", "mx18", address(usdc), address(oracle), toks, w, owner);

        vm.startPrank(owner);
        v18.setDepositFeeBps(0);
        big.mint(owner, 100e18); // 100 whole tokens @ $100 = $10,000
        big.approve(address(v18), type(uint256).max);
        v18.seedBasket(address(big), 100e18);
        vm.stopPrank();

        assertEq(v18.totalNavUsd6(), 10_000e6);
        assertEq(v18.balanceOf(owner), 10_000e18);

        vm.startPrank(alice);
        usdc.approve(address(v18), type(uint256).max);
        uint256 shares = v18.deposit(1_000e6, 0);
        assertEq(shares, 1_000e18);
        (uint256 u, uint256[] memory a) = v18.redeem(shares);
        vm.stopPrank();

        uint256 valueOut = u + a[0].mulDiv(100e8, 1e20);
        assertApproxEqAbs(valueOut, 1_000e6, 10, "18-dec round trip lost value");
    }

    // -------------------------------------------------------------- deposits

    function test_FirstDepositMintsAtNav() public {
        vm.prank(alice);
        uint256 shares = vault.deposit(1_000e6, 0);

        assertEq(shares, 1_000e18); // $1 anchor holds
        assertEq(vault.totalSupply(), 21_000e18);
        assertEq(vault.totalNavUsd6(), 21_000e6); // 20k inventory + 1k idle USDC
        assertEq(usdc.balanceOf(address(vault)), 1_000e6);
        assertEq(vault.navPerShareUsd6(), 1e6);
    }

    function test_SecondDepositGetsSamePerShareValue() public {
        vm.prank(alice);
        vault.deposit(1_000e6, 0);
        vm.prank(bob);
        uint256 shares = vault.deposit(500e6, 0);

        assertEq(shares, 500e18);
        assertEq(vault.navPerShareUsd6(), 1e6);
        assertEq(vault.balanceOf(bob), 500e18);
    }

    function test_PriceMoveFlowsIntoNav() public {
        vm.prank(alice);
        vault.deposit(1_000e6, 0);
        vm.prank(bob);
        vault.deposit(500e6, 0);

        vm.prank(owner);
        oracle.setPrice(address(stockA), 200e8); // AAPL doubles

        // 100e6 tokens * $200 + 200e6 tokens * $50 + 1500e6 idle USDC
        assertEq(vault.totalNavUsd6(), 31_500e6);
        // 31_500e6 * 1e18 / 21_500e18 = 1_465_116 (floor)
        assertEq(vault.navPerShareUsd6(), 1_465_116);
    }

    // ------------------------------------------------------------ entry fee

    function test_DepositFeeStaysInVault() public {
        vm.prank(owner);
        vault.setDepositFeeBps(100); // 1%

        vm.prank(alice);
        uint256 shares = vault.deposit(1_000e6, 0);

        // 1% fee: only 990e6 is credited toward shares.
        assertEq(shares, 990e18);
        // ...but the full 1,000 USDC is in the vault, so existing holders' NAV/share rose.
        assertEq(vault.totalNavUsd6(), 21_000e6);
        assertGt(vault.navPerShareUsd6(), 1e6);
    }

    function test_PreviewDepositMatchesDepositIncludingFee() public {
        vm.prank(owner);
        vault.setDepositFeeBps(100);

        uint256 quoted = vault.previewDeposit(1_000e6);
        vm.prank(alice);
        uint256 shares = vault.deposit(1_000e6, quoted);
        assertEq(shares, quoted);
    }

    function test_FeeCannotExceedCap() public {
        vm.startPrank(owner);
        vm.expectRevert(BasketVault.FeeTooHigh.selector);
        vault.setDepositFeeBps(501);
        vault.setDepositFeeBps(500); // the cap itself is allowed
        vm.stopPrank();
        assertEq(vault.depositFeeBps(), 500);
    }

    // ----------------------------------------------------- slippage / zero shares

    function test_MinSharesOutProtectsAgainstPriceMove() public {
        // User expects ~1,000 shares for 1,000 USDC. Before the tx lands the owner-set
        // oracle moves AAPL 10x, which would mint only ~182 shares.
        vm.prank(owner);
        oracle.setPrice(address(stockA), 1_000e8);

        uint256 actual = vault.previewDeposit(1_000e6);
        assertLt(actual, 1_000e18);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.SlippageExceeded.selector, actual, 1_000e18));
        vault.deposit(1_000e6, 1_000e18);
    }

    function test_DepositThatWouldMintZeroSharesReverts() public {
        // Absurd price pushes NAV so high that 1 USDC rounds to 0 shares. The old code
        // took the USDC anyway.
        vm.prank(owner);
        oracle.setPrice(address(stockA), 1e33);

        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroShares.selector);
        vault.deposit(1e6, 0);
    }

    // ------------------------------------------------- staleness / pause switches

    function test_StaleOracleBlocksUsdcDepositAndSeed() public {
        vm.prank(owner);
        vault.setMaxPriceAge(1 days);

        uint256 t0 = block.timestamp;
        vm.warp(t0 + 2 days);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.StalePrice.selector, 2 days, 1 days));
        vault.deposit(1_000e6, 0);

        vm.startPrank(owner);
        stockA.mint(owner, 1e6);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.StalePrice.selector, 2 days, 1 days));
        vault.seedBasket(address(stockA), 1e6);

        // Refreshing both prices unblocks the path.
        oracle.setPrice(address(stockA), A_PRICE);
        oracle.setPrice(address(stockB), B_PRICE);
        vm.stopPrank();

        vm.prank(alice);
        uint256 shares = vault.deposit(1_000e6, 0);
        assertEq(shares, 1_000e18);
    }

    function test_StalenessCheckIsOffByDefault() public {
        vm.warp(block.timestamp + 365 days);
        vm.prank(alice);
        uint256 shares = vault.deposit(1_000e6, 0);
        assertEq(shares, 1_000e18);
    }

    function test_StaleOracleDoesNotBlockRedeemOrInKindDeposit() public {
        vm.prank(alice);
        vault.deposit(1_000e6, 0);

        vm.prank(owner);
        vault.setMaxPriceAge(1 days);
        vm.warp(block.timestamp + 2 days);

        // Redeem reads no oracle.
        vm.prank(alice);
        vault.redeem(100e18);

        // In-kind deposit reads no oracle either.
        (uint256 usdcNeeded, uint256[] memory needed) = vault.previewDepositInKind(1_000e18);
        _giveStocks(bob, needed[0], needed[1]);
        vm.prank(bob);
        vault.depositInKind(1_000e18, needed, usdcNeeded);
        assertEq(vault.balanceOf(bob), 1_000e18);
    }

    function test_OwnerCanPauseUsdcDepositsButNotInKind() public {
        vm.prank(owner);
        vault.setUsdcDepositsPaused(true);

        vm.prank(alice);
        vm.expectRevert(BasketVault.UsdcDepositsPaused.selector);
        vault.deposit(1_000e6, 0);

        // In-kind path stays open while paused.
        (uint256 usdcNeeded, uint256[] memory needed) = vault.previewDepositInKind(1_000e18);
        _giveStocks(bob, needed[0], needed[1]);
        vm.prank(bob);
        vault.depositInKind(1_000e18, needed, usdcNeeded);

        vm.prank(owner);
        vault.setUsdcDepositsPaused(false);
        vm.prank(alice);
        vault.deposit(1_000e6, 0);
    }

    function test_OnlyOwnerCanChangeRiskParameters() public {
        bytes memory unauthorized = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);

        vm.startPrank(alice);
        vm.expectRevert(unauthorized);
        vault.setDepositFeeBps(0);
        vm.expectRevert(unauthorized);
        vault.setMaxPriceAge(1 days);
        vm.expectRevert(unauthorized);
        vault.setUsdcDepositsPaused(true);
        vm.expectRevert(unauthorized);
        vault.setMaxIdleUsdc(1);
        vm.stopPrank();
    }

    // -------------------------------------------------------------- deposit cap

    function test_DepositCapBoundsTheOraclePathButNotInKind() public {
        vm.prank(owner);
        vault.setMaxIdleUsdc(500e6); // $500 of idle USDC max

        vm.prank(alice);
        vault.deposit(400e6, 0); // under the cap: fine

        // A second deposit would push idle USDC to 900 > 500.
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.DepositCapExceeded.selector, 900e6, 500e6));
        vault.deposit(500e6, 0);

        // Exactly to the cap is allowed.
        vm.prank(bob);
        vault.deposit(100e6, 0);
        assertEq(usdc.balanceOf(address(vault)), 500e6);

        // The oracle-free in-kind path is NOT capped: bob can still add inventory.
        _giveStocks(bob, 10e6, 20e6);
        (uint256 usdcNeeded, uint256[] memory needed) = vault.previewDepositInKind(1_000e18);
        vm.prank(bob);
        vault.depositInKind(1_000e18, needed, usdcNeeded);
        assertEq(vault.balanceOf(bob), 1_100e18);
    }

    function test_DepositCapZeroMeansUncapped() public {
        // Default is 0 = uncapped: a large deposit goes through untouched.
        vm.prank(alice);
        vault.deposit(9_000e6, 0);
        assertEq(usdc.balanceOf(address(vault)), 9_000e6);

        // Setting a cap below the current idle balance locks the USDC path
        // entirely (projected idle 9_900e6 > 1_000e6) until it is lifted.
        vm.prank(owner);
        vault.setMaxIdleUsdc(1_000e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.DepositCapExceeded.selector, 9_900e6, 1_000e6));
        vault.deposit(900e6, 0);

        // Owner lifts the cap above the current idle balance: deposits flow again.
        vm.prank(owner);
        vault.setMaxIdleUsdc(10_000e6);
        vm.prank(alice);
        vault.deposit(900e6, 0);
    }

    // --------------------------------------------- stale-oracle arbitrage (finding #2)

    function test_StaleOracleArbitrage_ProfitsWhenThereIsNoFee() public {
        // Real market is 0.5% above the oracle (a normal Chainlink deviation lag).
        uint256 out = _roundTripAtRealPrices(A_PRICE * 1_005 / 1_000, B_PRICE * 1_005 / 1_000);
        // Documents the original vulnerability: free money taken from existing holders.
        assertGt(out, 10_000e6, "expected the no-fee path to be exploitable");
    }

    function test_EntryFeeCoversNormalFeedLag() public {
        vm.prank(owner);
        vault.setDepositFeeBps(100);

        uint256 out = _roundTripAtRealPrices(A_PRICE * 1_005 / 1_000, B_PRICE * 1_005 / 1_000);
        assertLt(out, 10_000e6, "a 1% fee should beat a 0.5% oracle lag");
    }

    function test_LargeGapStillBeatsFee_SoPauseIsTheControl() public {
        vm.prank(owner);
        vault.setDepositFeeBps(100);

        // Earnings-style +20% gap while the feed is frozen: the fee does not cover it.
        uint256 out = _roundTripAtRealPrices(A_PRICE * 12 / 10, B_PRICE * 12 / 10);
        assertGt(out, 10_000e6, "a 1% fee cannot cover a 20% gap");
    }

    function test_PauseStopsTheLargeGapAttack() public {
        vm.startPrank(owner);
        vault.setDepositFeeBps(100);
        vault.setUsdcDepositsPaused(true);
        vm.stopPrank();

        vm.prank(bob);
        vm.expectRevert(BasketVault.UsdcDepositsPaused.selector);
        vault.deposit(10_000e6, 0);
    }

    // --------------------------------------------------------- in-kind deposit

    function test_InKindDepositIsOracleFreeAndKeepsPerShareBacking() public {
        // Poison the oracle: the in-kind path must not care.
        vm.prank(owner);
        oracle.setPrice(address(stockA), 1e33);

        _giveStocks(alice, 1_000e6, 1_000e6);

        (uint256 usdcIn, uint256[] memory amounts) = vault.previewDepositInKind(1_000e18);
        assertEq(usdcIn, 0); // vault holds no idle USDC yet
        assertEq(amounts[0], 5e6); // 5% of 100e6
        assertEq(amounts[1], 10e6); // 5% of 200e6

        vm.prank(alice);
        vault.depositInKind(1_000e18, amounts, 0);

        assertEq(vault.balanceOf(alice), 1_000e18);
        assertEq(vault.totalSupply(), 21_000e18);
        // Per-share backing unchanged: balance/supply before == after (cross-multiplied).
        assertEq(stockA.balanceOf(address(vault)) * 20_000e18, 100e6 * vault.totalSupply());
        assertEq(stockB.balanceOf(address(vault)) * 20_000e18, 200e6 * vault.totalSupply());
    }

    function test_InKindDepositIncludesIdleUsdcLeg() public {
        vm.prank(alice);
        vault.deposit(1_000e6, 0); // vault now holds 1,000 idle USDC; supply 21,000e18

        (uint256 usdcIn, uint256[] memory amounts) = vault.previewDepositInKind(2_100e18); // 10%
        assertEq(usdcIn, 100e6);
        assertEq(amounts[0], 10e6);
        assertEq(amounts[1], 20e6);

        _giveStocks(bob, amounts[0], amounts[1]);
        vm.prank(bob);
        vault.depositInKind(2_100e18, amounts, usdcIn);

        assertEq(usdc.balanceOf(address(vault)), 1_100e6);
        assertEq(vault.balanceOf(bob), 2_100e18);
    }

    function test_InKindDepositRespectsLimits() public {
        (, uint256[] memory amounts) = vault.previewDepositInKind(1_000e18); // 5e6, 10e6

        uint256[] memory tooLow = new uint256[](2);
        tooLow[0] = amounts[0] - 1;
        tooLow[1] = amounts[1];
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.InKindLimitExceeded.selector, 0, amounts[0], tooLow[0]));
        vault.depositInKind(1_000e18, tooLow, 0);

        uint256[] memory wrongLength = new uint256[](1);
        vm.prank(alice);
        vm.expectRevert(BasketVault.LengthMismatch.selector);
        vault.depositInKind(1_000e18, wrongLength, 0);

        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAmount.selector);
        vault.depositInKind(0, amounts, 0);
    }

    function test_InKindDepositOnEmptyVaultReverts() public {
        (address[] memory toks, uint256[] memory w) = _single(address(stockA));
        BasketVault empty =
            new BasketVault("x", "x", address(usdc), address(oracle), toks, w, owner);
        vm.expectRevert(BasketVault.EmptyVault.selector);
        empty.previewDepositInKind(1e18);
    }

    // -------------------------------------------------------------- redemptions

    function test_RedeemPaysProRataSlice() public {
        vm.prank(alice);
        vault.deposit(1_000e6, 0);
        vm.prank(bob);
        vault.deposit(500e6, 0);

        // Alice redeems her entire position (supply 21_500e18 shares).
        vm.prank(alice);
        (uint256 usdcOut, uint256[] memory amounts) = vault.redeem(1_000e18);

        // Exact floors: 1000/21500 of each holding
        assertEq(usdcOut, 69_767_441); // 1_500e6 * 1000 / 21_500
        assertEq(amounts[0], 4_651_162); // 100e6 * 1000 / 21_500
        assertEq(amounts[1], 9_302_325); // 200e6 * 1000 / 21_500

        // Received value ~= deposited $1,000 (within rounding dust)
        uint256 valueOut = _valueAt(usdcOut, amounts, A_PRICE, B_PRICE);
        assertApproxEqAbs(valueOut, 1_000e6, 200, "redeem value drift");

        // Vault keeps the remainder, Alice's shares are gone
        assertEq(vault.balanceOf(alice), 0);
        assertEq(vault.totalSupply(), 20_500e18);
    }

    function test_RedeemMoreThanBalanceReverts() public {
        vm.prank(alice);
        vault.deposit(1_000e6, 0);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1e18)
        );
        vault.redeem(1e18);
    }

    function test_RedeemSkippingLetsHolderEscapeABlockedAsset() public {
        // Vault whose first constituent has a transfer blocklist (models a B20 policy).
        MockBlocklistToken blockable = new MockBlocklistToken("Blockable A", "bA", 6, owner);
        vm.prank(owner);
        oracle.setPrice(address(blockable), A_PRICE);

        (address[] memory toks, uint256[] memory w) = _basket(address(blockable), address(stockB));
        BasketVault v =
            new BasketVault("x", "x", address(usdc), address(oracle), toks, w, owner);

        vm.startPrank(owner);
        v.setDepositFeeBps(0);
        blockable.mint(owner, SEED_A);
        stockB.mint(owner, SEED_B);
        blockable.approve(address(v), type(uint256).max);
        stockB.approve(address(v), type(uint256).max);
        v.seedBasket(address(blockable), SEED_A);
        v.seedBasket(address(stockB), SEED_B);
        v.transfer(alice, 1_000e18);
        blockable.setBlocked(alice, true); // alice can no longer receive the blockable token
        vm.stopPrank();

        // Plain redeem reverts: one blocked asset bricks the whole redemption.
        vm.prank(alice);
        vm.expectRevert();
        v.redeem(1_000e18);

        // Skipping bit 0 (the blockable token) lets alice take everything else.
        vm.prank(alice);
        v.redeemSkipping(1_000e18, 1);

        assertEq(stockB.balanceOf(alice), 10e6); // 1,000 / 20,000 of 200e6
        assertEq(blockable.balanceOf(alice), 0);
        assertEq(v.balanceOf(alice), 0);
        assertEq(blockable.balanceOf(address(v)), SEED_A); // skipped slice stays in the vault
    }

    function test_RedeemSkippingUsdcBitAndBadMask() public {
        vm.prank(alice);
        vault.deposit(1_000e6, 0); // alice 9,000 USDC left, holds 1,000e18 shares

        // n = 2 constituents, so bit 2 skips idle USDC.
        vm.prank(alice);
        (uint256 usdcOut, uint256[] memory amounts) = vault.redeemSkipping(500e18, 1 << 2);
        assertEq(usdcOut, 0);
        assertGt(amounts[0], 0);
        assertGt(amounts[1], 0);
        assertEq(usdc.balanceOf(alice), 9_000e6);
        assertEq(usdc.balanceOf(address(vault)), 1_000e6); // skipped USDC stayed

        // Bit 3 is out of range for a 2-token basket.
        vm.prank(alice);
        vm.expectRevert(BasketVault.BadSkipMask.selector);
        vault.redeemSkipping(1e18, 1 << 3);
    }

    function test_ZeroAmountsRevert() public {
        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAmount.selector);
        vault.deposit(0, 0);

        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAmount.selector);
        vault.redeem(0);

        vm.prank(owner);
        vm.expectRevert(BasketVault.ZeroAmount.selector);
        vault.seedBasket(address(stockA), 0);
    }

    // ------------------------------------------------------------ access control

    function test_OnlyOwnerCanSeedAndSetPrices() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.seedBasket(address(stockA), 1e6);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        oracle.setPrice(address(stockA), 101e8);
    }

    function test_SeedRejectsTokensOutsideBasket() public {
        vm.startPrank(owner);
        MockToken outsider = new MockToken("Mock Tokenized Nvidia", "mNVDA", 6, owner);
        oracle.setPrice(address(outsider), 182e8);
        outsider.mint(owner, 10e6);
        outsider.approve(address(vault), type(uint256).max);

        vm.expectRevert(abi.encodeWithSelector(BasketVault.NotInBasket.selector, address(outsider)));
        vault.seedBasket(address(outsider), 10e6);
        vm.stopPrank();
    }

    // ------------------------------------------------------------- fuzz / invariants

    function testFuzz_ImmediateRoundTripNeverLosesMoreThanDust(uint256 amountX) public {
        amountX = bound(amountX, 1e6, 500_000e6);
        vm.prank(owner);
        usdc.mint(alice, amountX);

        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        uint256 shares = vault.deposit(amountX, 0);
        (uint256 usdcOut, uint256[] memory amounts) = vault.redeem(shares);
        vm.stopPrank();

        uint256 valueOut = _valueAt(usdcOut, amounts, A_PRICE, B_PRICE);

        // Floor rounding on 3 payout legs + share mint; dust bound: 200 units = $0.0002
        assertGe(valueOut, amountX - 200, "user lost more than rounding dust");
        assertLe(valueOut, amountX, "user gained value out of nowhere");

        // Round trip restored supply to the owner's seeded position, fully backed
        assertEq(vault.totalSupply(), 20_000e18);
        assertGe(vault.navPerShareUsd6(), 1e6);
    }

    function testFuzz_RoundTripWithAnyFeeNeverProfitsAtFairPrices(uint256 amountX, uint256 feeBps) public {
        amountX = bound(amountX, 1e6, 500_000e6);
        feeBps = bound(feeBps, 0, 500);
        vm.startPrank(owner);
        vault.setDepositFeeBps(feeBps);
        usdc.mint(alice, amountX);
        vm.stopPrank();

        vm.startPrank(alice);
        usdc.approve(address(vault), type(uint256).max);
        uint256 shares = vault.deposit(amountX, 0);
        (uint256 usdcOut, uint256[] memory amounts) = vault.redeem(shares);
        vm.stopPrank();

        assertLe(_valueAt(usdcOut, amounts, A_PRICE, B_PRICE), amountX, "profit at fair prices");
    }

    function testFuzz_InKindRoundTripNeverGains(uint256 shares) public {
        shares = bound(shares, 1, 5_000e18);
        _giveStocks(alice, 1_000e6, 1_000e6);

        (uint256 usdcIn, uint256[] memory inAmounts) = vault.previewDepositInKind(shares);
        vm.startPrank(alice);
        vault.depositInKind(shares, inAmounts, usdcIn);
        (uint256 usdcOut, uint256[] memory outAmounts) = vault.redeem(shares);
        vm.stopPrank();

        assertLe(usdcOut, usdcIn);
        assertLe(outAmounts[0], inAmounts[0], "token A gained on round trip");
        assertLe(outAmounts[1], inAmounts[1], "token B gained on round trip");
    }

    function test_ShareSupplyAlwaysBackedByNav() public {
        // Over a few deposits, NAV per share must never drop below the $1 anchor
        vm.prank(alice);
        vault.deposit(1_000e6, 0);
        vm.prank(bob);
        vault.deposit(500e6, 0);
        vm.prank(alice);
        vault.deposit(7_777e6, 0);

        assertGe(vault.navPerShareUsd6(), 1e6);
        assertEq(vault.totalNavUsd6(), 29_277e6);
    }
}
