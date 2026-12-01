# MaxxBaskets

Programmable stock baskets on Base. Each basket is one ERC-20 share token backed by a set of tokenized stocks held in a vault, so a user can hold a whole index (for example a "Mag 7" basket) as a single token and move in or out in one transaction. On top of the vault sits a programmable layer: allocation policies written as contracts, a permissionless rebalancer, a one-click zapper, flash-mintable shares and a corporate-action (stock split) workflow.

Built for the **Base Stocks Maxxing** hackathon, Programmable Stock Markets track. Everything here is a tested prototype on mock tokens. It is not deployed on any network and has not been audited.

## See it in one command

```bash
forge script script/E2EM4.s.sol
```

Prints a five-act story using mock stocks and a mock swap router (no network, no wallet needed):

1. NVDA rallies 25 percent and basket NAV per share follows it.
2. A random wallet (not the owner) calls `rebalance()` and the basket trades toward its 50/50 policy. Each swap is capped at $20,000, so one call corrects part of the drift and repeated calls finish the job.
3. A user buys the basket with raw NVDA and sells it back to USDC, one call each.
4. The flash-mint cap is shown.
5. NVDA splits 4:1 and anyone can run the consistency check; NAV per share does not move.

## How a basket works

`BasketVault` is both the vault and the share token (18 decimals, $1 anchor).

There are three ways in and out, from safest to most oracle-dependent:

1. **In-kind deposit / redeem (no oracle).** Supply or receive a pro-rata slice of every holding in raw token units. Oracle lag, stale feeds and market hours cannot move value between holders.
2. **USDC deposit.** Shares are minted at oracle NAV. Protected by an entry fee that stays in the vault, a `minSharesOut` bound, an optional staleness check (`maxPriceAge`), an optional idle-USDC cap (`maxIdleUsdc`) and an owner pause.
3. **Owner seeding.** The basket owner contributes inventory of one constituent in exchange for shares.

Prices come from `IPriceOracle`. `ChainlinkPriceOracle` is the production adapter (normalises any feed decimals to 8). `StockPriceOracle` is an owner-set mock for tests and demos only.

## The programmable layer

| Module | What it does |
|---|---|
| `src/policy/` | `IPolicy` contracts return a basket's target weights on-chain: `StaticPolicy` (the published weights), `InverseVolPolicy` (weights by inverse variance of windowed returns), `MomentumPolicy` (top-K by lookback return). |
| `BasketRebalancer` | Anyone can call `rebalance(vault)`. It reads the vault's policy, measures drift and trades through an Aerodrome-shaped router. Guards: policy sums to 10,000 bps, oracle freshness, a router-vs-oracle deviation breaker, an oracle-derived `minOut`, a pre-trade quote check and per-swap size caps. `deployCash` reinvests idle USDC into underweight legs. |
| `BasketZapper` | `zapIn` swaps any token to USDC and mints shares at NAV through the vault's guarded path. `zapOut` redeems in kind, sells each leg into USDC and optionally swaps into any output token. |
| `flashMintShares` | ERC-3156-style flash minting of basket shares, capped at 25 percent of supply by default. Supply-derived views revert during the callback (see Risks). |
| `CorporateActions` | Two-phase stock-split workflow. `announceSplit` snapshots price and NAV per share, and the permissionless `confirmSplit` checks that the new price matches the ratio and that NAV per share is continuous. |
| Baskets of baskets | A vault share is a plain ERC-20, so a basket can hold other baskets (covered in `test/BasketOfBaskets.t.sol`). |

## Risks we designed for

| Risk | Control |
|---|---|
| 18-decimal stock tokens mispriced by 1e12 | Decimals read per token at construction and used in NAV maths |
| Stale oracle lets a depositor take value from holders | Oracle-free in-kind path, entry fee, `maxPriceAge`, owner pause for USDC deposits |
| One blocked token (transfer policy / pause) bricks every redemption | `redeemSkipping(shares, mask)` lets a holder forgo a blocked asset |
| Share-inflation via redeem-to-dust then donation | Redemptions cannot leave a non-zero supply below `MIN_SUPPLY` (1e12 wei of shares) |
| Slippage and zero-share deposits | `minSharesOut` on `deposit`; deposits that mint zero shares revert |
| Duplicate / zero / USDC constituents, token-count DoS | Rejected at construction, max 32 tokens, `SafeERC20` everywhere |
| Flash-minted supply makes NAV per share read too low inside the callback (read-only reentrancy for anything pricing the share) | `navPerShareUsd6` and the preview functions revert with `FlashInProgress` while a flash mint is outstanding |
| Rebalancer or zapper trading into a market that disagrees with the feed | Deviation breaker and oracle-derived `minOut` before every swap |

## Known limits (honest list)

- **Mock router.** The demo and tests use `MockSwapRouter`, a price book with unlimited depth. Real pools move on trades and tokenized stocks may not all have deep pools. The Aerodrome-shaped interface has not been run on a Base fork.
- **No AMM for the share, but legs still need liquidity.** The basket share itself needs no pool, because it is minted and redeemed at NAV. The zapper and rebalancer still swap each stock leg through a DEX, so they depend on liquidity in those pools.
- **Permissionless rebalancing can be sandwiched.** Per-swap caps and `slippageBps` bound the loss on each swap, but they do not remove it. Keep `slippageBps` low and use a private transaction route in production.
- **Policies need a keeper for `observe()`.** `InverseVolPolicy` and `MomentumPolicy` use recorded price history, so someone has to call `observe` regularly. Rebalancing itself is permissionless.
- **Owner powers.** The owner can pause USDC deposits, set fees and caps, and `approveAsset` any token to any spender, which is a drain primitive. The owner must be a multisig, ideally behind a timelock, before holding real funds. It is a single key in this demo.
- **Split check is a consistency check, not trustless.** `confirmSplit` verifies that the oracle price and the vault's balances agree with the announced ratio. The oracle owner and the token issuer are still trusted, and `CorporateActions` is typed to the mock `StockPriceOracle`. Real tokenized stocks may use a multiplier instead of changing balances.
- **Flash-minted shares and raw reads.** The vault's own views fail closed during a flash mint, but a protocol that reads `totalSupply()` directly cannot be protected. Integrators should price the share only through `navPerShareUsd6`.
- A USDC deposit sits as idle USDC until a rebalance deploys it. A 100 bps entry fee does not cover very large price gaps, so pausing USDC deposits around earnings and market open/close is the real control.
- Chainlink equity feeds run 24/5 and hold their last value off-hours, so `maxPriceAge` catches a dead feed but not a closed market.
- Real B20 token decimals and multiplier behaviour are unverified and must be checked on a Base fork before mainnet.

## Run it

Requires [Foundry](https://getfoundry.sh).

```bash
git clone --recurse-submodules <this-repo-url>
cd maxx-baskets
forge build
forge test -vv
```

Expected result: all tests pass (113 at the time of writing; the vault, oracle, minimum-supply, flash, zapper, rebalancer, policy, corporate-action, basket-of-baskets and deploy-script suites).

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
src/BasketVault.sol            vault + share token (+ flash mint)
src/oracle/                    IPriceOracle, ChainlinkPriceOracle, StockPriceOracle (mock)
src/policy/                    IPolicy, StaticPolicy, InverseVolPolicy, MomentumPolicy
src/rebalance/                 BasketRebalancer
src/zap/                       BasketZapper
src/actions/                   CorporateActions
src/router/                    IStockSwapRouter, MockSwapRouter (demo)
src/flash/                     IFlashBasketReceiver
src/mock/                      MockToken, FaucetUSDC, MockBlocklistToken, MockAggregator
script/Deploy.s.sol            demo deployment (7-stock basket + faucet USDC)
script/E2EM4.s.sol             the five-act local demo
test/                          one suite per module
PATCH_NOTES.md                 reasoning behind each hardening change
PATCH_NOTES_M4.md              what the programmable layer adds and how it was reviewed
```

## License

MIT
