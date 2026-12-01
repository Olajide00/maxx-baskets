// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";
import {IFlashBasketReceiver} from "../src/flash/IFlashBasketReceiver.sol";

/// @dev Modes: HOLD = keep shares until burn (success);
///      DUMP = send them away (burn must fail);
///      WRONG = return a bogus magic value;
///      REENTRANT = call vault.deposit inside the callback;
///      PAY_FEE = pull the extra fee shares from a donor;
///      READ_NAV / READ_PREVIEW = read a supply-derived view while supply is
///      inflated (must revert: read-only reentrancy guard).
enum FlashMode {
    HOLD,
    DUMP,
    WRONG,
    REENTRANT,
    PAY_FEE,
    READ_NAV,
    READ_PREVIEW
}

contract FlashReceiver is IFlashBasketReceiver {
    bytes32 constant MAGIC = keccak256("BasketVault.onFlashMintShares");

    BasketVault public immutable vault;
    MockToken public immutable usdc;
    FlashMode public mode;
    address public donor;
    uint256 public lastShares;

    constructor(BasketVault vault_, MockToken usdc_) {
        vault = vault_;
        usdc = usdc_;
    }

    function configure(FlashMode mode_, address donor_) external {
        mode = mode_;
        donor = donor_;
    }

    function onFlashMintShares(address, uint256 shares, bytes calldata) external returns (bytes32) {
        lastShares = shares;
        if (mode == FlashMode.DUMP) {
            vault.transfer(donor, vault.balanceOf(address(this)));
        } else if (mode == FlashMode.WRONG) {
            return keccak256("wrong");
        } else if (mode == FlashMode.REENTRANT) {
            // Any vault entry/exit path is reentrancy-guarded: this must
            // revert, failing the whole flash call.
            usdc.approve(address(vault), type(uint256).max);
            vault.deposit(1e6, 0);
        } else if (mode == FlashMode.PAY_FEE) {
            // Simulate the borrower buying the fee shares on the market.
            uint256 fee = vault.flashFee(shares);
            if (fee > 0) vault.transferFrom(donor, address(this), fee);
        } else if (mode == FlashMode.READ_NAV) {
            vault.navPerShareUsd6();
        } else if (mode == FlashMode.READ_PREVIEW) {
            vault.previewRedeem(1e18);
        }
        return MAGIC;
    }
}

/// @notice Flash-mint of basket shares: mechanics, caps, fees, reentrancy.
contract FlashBasketTest is Test {
    MockToken internal usdc;
    MockToken internal stockA;
    MockToken internal stockB;
    StockPriceOracle internal oracle;
    BasketVault internal vault;

    address internal owner = makeAddr("vault-owner");
    address internal alice = makeAddr("alice");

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

        stockA.mint(owner, 100e6);
        stockB.mint(owner, 200e6);
        stockA.approve(address(vault), type(uint256).max);
        stockB.approve(address(vault), type(uint256).max);
        vault.seedBasket(address(stockA), 100e6);
        vault.seedBasket(address(stockB), 200e6);
        vault.setDepositFeeBps(0);

        usdc.mint(alice, 10_000e6);
        vm.stopPrank();
        vm.prank(alice);
        usdc.approve(address(vault), type(uint256).max);
    }

    // ------------------------------------------------------------- receiver

    FlashReceiver internal receiver;

    function setUp2() internal {
        receiver = new FlashReceiver(vault, usdc);
    }

    // ---------------------------------------------------------------- tests

    function test_FlashMint_Hold_Success() public {
        setUp2();
        vm.prank(alice);
        vault.flashMintShares(address(receiver), 1_000e18, "");
        assertEq(receiver.lastShares(), 1_000e18);
        assertEq(vault.totalSupply(), 20_000e18, "supply net-zero after the burn");
        assertEq(vault.balanceOf(address(receiver)), 0);
    }

    function test_FlashMint_DumpShares_Reverts() public {
        setUp2();
        receiver.configure(FlashMode.DUMP, alice);
        vm.prank(alice);
        vm.expectRevert(); // ERC20 insufficient balance on the final burn
        vault.flashMintShares(address(receiver), 1_000e18, "");
    }

    function test_FlashMint_BadCallback_Reverts() public {
        setUp2();
        receiver.configure(FlashMode.WRONG, alice);
        vm.prank(alice);
        vm.expectRevert(BasketVault.BadFlashCallback.selector);
        vault.flashMintShares(address(receiver), 1_000e18, "");
    }

    function test_FlashMint_ReentrantDeposit_Reverts() public {
        setUp2();
        receiver.configure(FlashMode.REENTRANT, alice);
        // Give the receiver the funds it would need — only the guard stops it.
        vm.startPrank(owner);
        usdc.mint(address(receiver), 1e6);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vault.flashMintShares(address(receiver), 1_000e18, "");
    }

    function test_FlashMint_NavPerShareViewRevertsDuringCallback() public {
        // Inflated supply would make NAV/share read ~20% too low inside the
        // callback; an integrator pricing the share off it could be liquidated
        // against a false price. The view fails closed instead.
        setUp2();
        receiver.configure(FlashMode.READ_NAV, alice);
        vm.prank(alice);
        vm.expectRevert(BasketVault.FlashInProgress.selector);
        vault.flashMintShares(address(receiver), 1_000e18, "");
    }

    function test_FlashMint_PreviewViewsRevertDuringCallback() public {
        setUp2();
        receiver.configure(FlashMode.READ_PREVIEW, alice);
        vm.prank(alice);
        vm.expectRevert(BasketVault.FlashInProgress.selector);
        vault.flashMintShares(address(receiver), 1_000e18, "");
    }

    function test_FlashMint_ViewsWorkAgainAfterTheFlash() public {
        setUp2();
        vm.prank(alice);
        vault.flashMintShares(address(receiver), 1_000e18, "");
        assertEq(vault.navPerShareUsd6(), 1e6, "NAV/share back to $1.00");
        (uint256 usdcOut, uint256[] memory amounts) = vault.previewRedeem(1e18);
        assertEq(usdcOut, 0);
        assertEq(amounts.length, 2);
    }

    function test_FlashMint_CapEnforced() public {
        setUp2();
        // Supply 20,000 shares; default cap 25% = 5,000 shares.
        assertEq(vault.maxFlashShares(), 5_000e18);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(BasketVault.FlashCapExceeded.selector, uint256(5_000e18 + 1), uint256(5_000e18))
        );
        vault.flashMintShares(address(receiver), 5_000e18 + 1, "");
        vm.prank(alice);
        vault.flashMintShares(address(receiver), 5_000e18, ""); // exactly at cap
    }

    function test_FlashMint_FeeIsBurnedWithPrincipal() public {
        setUp2();
        vm.startPrank(owner);
        vault.setFlashFeeBps(10); // 0.1%
        vm.stopPrank();

        // Donor (owner) holds shares to cover the fee, receiver pulls them.
        receiver.configure(FlashMode.PAY_FEE, owner);
        vm.prank(owner);
        vault.approve(address(receiver), type(uint256).max);

        vm.prank(alice);
        vault.flashMintShares(address(receiver), 1_000e18, "");
        assertEq(receiver.lastShares(), 1_000e18);
        assertEq(vault.balanceOf(address(receiver)), 0, "principal + fee all returned");
        // The fee shares were burned from circulation: a deflationary flash
        // fee paid by the borrower, benefiting every holder. 10 bps of
        // 1,000 shares = 1 whole share = 1e18 raw units.
        assertEq(vault.totalSupply(), 20_000e18 - 1e18, "supply down by exactly the fee");
    }

    function test_FlashMint_ZeroAndZeroAddress_Revert() public {
        setUp2();
        vm.prank(alice);
        vm.expectRevert(BasketVault.InvalidFlashReceiver.selector);
        vault.flashMintShares(address(0), 1_000e18, "");
        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAmount.selector);
        vault.flashMintShares(address(receiver), 0, "");
    }

    function test_FlashCap_SettingsGuarded() public {
        vm.startPrank(owner);
        vm.expectRevert(BasketVault.FlashCapTooBig.selector);
        vault.setFlashCapBps(10_001);
        vault.setFlashCapBps(5_000);
        vm.stopPrank();
        assertEq(vault.flashCapBps(), 5_000);

        vm.prank(alice);
        vm.expectRevert(); // OwnableUnauthorizedAccount
        vault.setFlashFeeBps(1);
    }

    function test_ApproveAsset_OwnerOnly() public {
        vm.startPrank(owner);
        vault.approveAsset(address(usdc), alice, 5e6);
        vm.stopPrank();
        assertEq(usdc.allowance(address(vault), alice), 5e6);
        vm.prank(alice);
        vm.expectRevert(); // OwnableUnauthorizedAccount
        vault.approveAsset(address(usdc), alice, 1e6);
    }
}
