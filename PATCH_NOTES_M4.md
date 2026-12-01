# M4: the programmable layer, and how it was reviewed

M4 adds five modules on top of the hardened vault: allocation policies, a permissionless rebalancer, a
zapper, flash-minted shares, and a stock-split workflow. See README.md for what each does.

## Review status (read this first)

The M4 code was generated separately from the hardened M3 vault and merged afterwards. The merge was
reviewed by reading every new contract and diffing the vault against M3. The reviewer had no Solidity
compiler, so the merge has to be confirmed with `forge build && forge test` before it is trusted.
Nothing here has been audited.

## Changes made during review

1. **Restored `MIN_SUPPLY`.** The M4 vault was built from a tree that predated the share-inflation fix,
   so it silently removed `MIN_SUPPLY`, `BelowMinSupply` and the check in `_redeem`. All three are back,
   with `test/MinSupply.t.sol` (3 tests).
2. **Flash-mint read-only reentrancy.** While shares are flash-minted, supply is inflated by up to 25%,
   so `navPerShareUsd6()` and the preview functions would report a price up to 20% too low to any
   contract reading them inside the callback. They now revert with `FlashInProgress` during a flash
   mint. Three new tests in `test/FlashBasket.t.sol`.
3. **Deploy scripts.** M4's own `Deploy.s.sol` and `DeployM4.s.sol` were dropped. `DeployM4` depended on a
   JSON manifest written by M4's `Deploy.s.sol`, which is a different deployment from the tested one in
   this repo. `script/Deploy.s.sol` (the 7-stock demo with `FaucetUSDC`) is kept, and
   `script/E2EM4.s.sol` is the one-command demo.
4. **Claims removed.** Statements that were not true as written were dropped from the docs and demo output:
   a hard-coded "105 assertions green", "MEV-resistant", "a hostile keeper can at worst help the basket",
   "no AMM / nothing to attack", "keeperless", "nothing about a split is trusted", and claims that no one
   else has built these features.

## Findings reviewed and documented, not changed

- `approveAsset` lets the owner approve any token to any spender, which is a drain primitive. Needs a
  multisig / timelock owner.
- A permissionless `rebalance` swap can be sandwiched. `slippageBps` and per-swap caps bound the loss
  per swap, they do not remove it.
- Policies that use price history need regular `observe()` calls, and the timing of those calls can
  influence the signal.
- `confirmSplit` checks consistency between the oracle price and vault balances. It does not remove trust
  in the oracle owner or the issuer, and it is typed to the mock `StockPriceOracle`.
- `BasketZapper.zapIn` returns the zapper's entire USDC balance to the caller as "dust", so any USDC
  stranded in the zapper goes to the next caller. The zapper should never be left holding funds.
- `MockSwapRouter` has unlimited depth, so the demo says nothing about real slippage.

## Counts

113 tests expected: 105 from M4 (which includes the 40 original vault tests plus 2 deposit-cap tests),
3 minimum-supply tests, 2 deploy-script tests and 3 new flash-guard tests.
