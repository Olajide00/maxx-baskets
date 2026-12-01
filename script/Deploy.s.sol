// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

import {MockToken} from "../src/mock/MockToken.sol";
import {FaucetUSDC} from "../src/mock/FaucetUSDC.sol";
import {StockPriceOracle} from "../src/oracle/StockPriceOracle.sol";
import {BasketVault} from "../src/BasketVault.sol";

/// @notice Testnet demo deployment: mock USDC (with faucet), 7 mock tokenized stocks, a
///         mock price oracle (demo prices) and one "Mag 7" BasketVault seeded with
///         $1,000 of each stock.
/// @dev    Usage (Base Sepolia):
///           forge script script/Deploy.s.sol --rpc-url https://sepolia.base.org \
///             --account <keystore-name> --broadcast
///         Demo prices are made-up round numbers and are NOT market data.
contract Deploy is Script {
    uint256 internal constant SEED_USD6 = 1_000e6; // $1,000 of each stock

    function run() external returns (BasketVault vault, FaucetUSDC usdc, StockPriceOracle oracle) {
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();

        usdc = new FaucetUSDC(deployer);
        oracle = new StockPriceOracle(deployer);

        uint256[7] memory prices =
            [uint256(230e8), 430e8, 190e8, 210e8, 140e8, 590e8, 350e8]; // USD, 8 decimals

        address[] memory toks = new address[](7);
        toks[0] = address(_stock(deployer, oracle, "Mock Apple", "mAAPL", prices[0]));
        toks[1] = address(_stock(deployer, oracle, "Mock Microsoft", "mMSFT", prices[1]));
        toks[2] = address(_stock(deployer, oracle, "Mock Alphabet", "mGOOGL", prices[2]));
        toks[3] = address(_stock(deployer, oracle, "Mock Amazon", "mAMZN", prices[3]));
        toks[4] = address(_stock(deployer, oracle, "Mock Nvidia", "mNVDA", prices[4]));
        toks[5] = address(_stock(deployer, oracle, "Mock Meta", "mMETA", prices[5]));
        toks[6] = address(_stock(deployer, oracle, "Mock Tesla", "mTSLA", prices[6]));

        uint256[] memory weights = new uint256[](7);
        for (uint256 i = 0; i < 6; ++i) {
            weights[i] = 1429;
        }
        weights[6] = 1426; // 6 * 1429 + 1426 = 10,000

        vault = new BasketVault(
            "MaxxBaskets Mag 7", "mxMAG7", address(usdc), address(oracle), toks, weights, deployer
        );

        _seed(deployer, vault, toks, prices);

        vm.stopBroadcast();

        _log(deployer, usdc, oracle, vault, toks);
    }

    /// @dev Seed $1,000 of each stock. raw units = value6 * 1e8 / price8 (6-decimal tokens).
    function _seed(address deployer, BasketVault vault, address[] memory toks, uint256[7] memory prices)
        internal
    {
        for (uint256 i = 0; i < 7; ++i) {
            uint256 amount = (SEED_USD6 * 1e8) / prices[i];
            MockToken t = MockToken(toks[i]);
            t.mint(deployer, amount);
            t.approve(address(vault), amount);
            vault.seedBasket(toks[i], amount);
        }
    }

    function _log(
        address deployer,
        FaucetUSDC usdc,
        StockPriceOracle oracle,
        BasketVault vault,
        address[] memory toks
    ) internal view {
        console2.log("deployer         ", deployer);
        console2.log("mUSDC (faucet)   ", address(usdc));
        console2.log("oracle           ", address(oracle));
        console2.log("vault mxMAG7     ", address(vault));
        for (uint256 i = 0; i < 7; ++i) {
            console2.log(MockToken(toks[i]).symbol(), toks[i]);
        }
    }

    function _stock(
        address deployer,
        StockPriceOracle oracle,
        string memory name_,
        string memory symbol_,
        uint256 price8
    ) internal returns (MockToken t) {
        t = new MockToken(name_, symbol_, 6, deployer);
        oracle.setPrice(address(t), price8);
    }
}
