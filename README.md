# MaxxBaskets

Programmable stock baskets on Base. Each basket is one ERC-20 share token backed by a set of tokenized stocks held in a vault, so a user can hold a whole index (for example a "Mag 7" basket) as a single token and move in or out in one transaction.

Built for the **Base Stocks Maxxing** hackathon, Programmable Stock Markets track.

## How a basket works

`BasketVault` is both the vault and the share token (18 decimals, $1 anchor).

There are three ways in and out, from safest to most oracle-dependent:

1. **In-kind deposit / redeem (no oracle).** Supply or receive a pro-rata slice of every holding in raw token units. Oracle lag, stale feeds and market hours cannot move value between holders. This is the path market makers and LPs should use.
2. **USDC deposit.** Shares are minted at oracle NAV. This path is protected by a 100 bps entry fee that stays in the vault, a `minSharesOut` slippage bound, an optional staleness check (`maxPriceAge`) and an owner pause.
3. **Owner seeding.** The basket owner (market maker) contributes inventory of one constituent in exchange for shares.

Prices come from `IPriceOracle`. `ChainlinkPriceOracle` is the production adapter (normalises any feed decimals to 8). `StockPriceOracle` is an owner-set mock for tests and demos only.

## Risks we designed for

| Risk | Control |
|---|---|
| 18-decimal stock tokens mispriced by 1e12 | Decimals read per token at construction and used in NAV maths |
| Stale oracle lets a depositor take value from holders | Oracle-free in-kind path, entry fee, `maxPriceAge`, owner pause for USDC deposits |
| One blocked token (transfer policy / pause) bricks every redemption | `redeemSkipping(shares, mask)` lets a holder forgo a blocked asset |
| Share-inflation via redeem-to-dust then donation | Redemptions cannot leave a non-zero supply below `MIN_SUPPLY` (1e12 wei of shares) |
| Slippage and zero-share deposits | `minSharesOut` on `deposit`; deposits that mint zero shares revert |
| Duplicate / zero / USDC constituents, token-count DoS | Rejected at construction, max 32 tokens, `SafeERC20` everywhere |

## Known limits (honest list)

- A USDC deposit sits as idle USDC. There is no DEX rebalance route yet, so `weightsBps` is informational until one is added.
- A 100 bps fee does not cover very large price gaps (for example an earnings move while the equity feed holds its last value). Pausing USDC deposits around earnings and market open/close is the real control.
- Chainlink equity feeds run 24/5 and hold their last value off-hours, so `maxPriceAge` catches a dead feed but not a closed market.
- The owner is a single key in this demo. Use a multisig before holding real funds.
- Real B20 token decimals and multiplier behaviour are unverified and must be checked on a Base fork before mainnet.

## Run it

Requires [Foundry](https://getfoundry.sh).

```bash
git clone --recurse-submodules <this-repo-url>
cd maxx-baskets
forge build
forge test -vv
```

Expected result: 53 tests pass (40 vault tests including 3 fuzz tests, 8 oracle tests, 3 minimum-supply regression tests, 2 deploy-script tests).

## Deploy a demo yourself (Base Sepolia)

The repo includes a one-command demo deployment: a 7-stock "Mag 7" basket with mock stock tokens, a mock price oracle, and a `FaucetUSDC` token that anyone can mint from (`faucet()` gives 10,000 mUSDC). It is not deployed live; the script is tested end to end in `test/Deploy.t.sol`.

```bash
cast wallet new ~/.foundry/keystores demo        # creates an encrypted keystore, then fund it with Base Sepolia ETH
forge script script/Deploy.s.sol \
  --rpc-url https://sepolia.base.org \
  --account demo --broadcast
```

Then call `faucet()` on the printed FaucetUSDC address, `approve` the vault, and use `deposit` / `redeem`. To see the same flow without any network, run `forge test --match-contract DeployTest -vv`.

## Layout

```
src/BasketVault.sol            vault + share token
src/oracle/                    IPriceOracle, ChainlinkPriceOracle, StockPriceOracle (mock)
src/mock/                      MockToken, FaucetUSDC, MockBlocklistToken, MockAggregator
script/Deploy.s.sol            demo deployment (7-stock basket + faucet USDC)
test/                          BasketVault.t.sol, PriceOracles.t.sol, MinSupply.t.sol, Deploy.t.sol
PATCH_NOTES.md                 reasoning behind each hardening change
```

## License

MIT
