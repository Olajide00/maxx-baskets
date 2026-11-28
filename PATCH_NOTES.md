# MaxxBaskets M2 → hardened patch

**Status: written but NOT compiled or run.** The environment I worked in had no Foundry/solc, so I
reviewed every file by hand and replayed the hard-coded test numbers in Python (all matched).
Expect to fix a typo or two. Run this first, in WSL:

```bash
cd contracts
forge build
forge test -vv
```

## How to apply

Unzip over your `contracts/` folder (same relative paths). Files that change:

| File | Change |
|---|---|
| `src/BasketVault.sol` | rewritten (see below) |
| `src/oracle/IPriceOracle.sol` | new: `getPriceUsd8` + `getPriceData` (price, updatedAt) |
| `src/oracle/StockPriceOracle.sol` | now stamps `updatedAt` on every write |
| `src/oracle/ChainlinkPriceOracle.sol` | new: production adapter, normalises any feed decimals to 8 |
| `src/mock/MockAggregator.sol` | new: Chainlink test double |
| `src/mock/MockBlocklistToken.sol` | new: models a B20 transfer-policy block |
| `test/BasketVault.t.sol` | your tests adapted + ~25 new ones |
| `test/PriceOracles.t.sol` | new |
| `scripts/verify_m2_e2e.sh` | no hard-coded paths, new `deposit` signature, fee set to 0 for the drift check |

`script/Deploy.s.sol` needs no change (constructor signature and `getPriceUsd8` are unchanged).

## What was wrong, and the fix

1. **Decimals bug (critical).** NAV did `balance * price / 1e8`, which is only right for 6-decimal
   tokens. An 18-decimal stock overstated NAV by 1e12, so a $1,000 deposit redeemed ≈ $0.
   *Fix:* read each token's decimals at construction, use `10 ** (decimals + 2)` as the divisor.
   Also rejects USDC that isn't 6 decimals. Test: `test_EighteenDecimalConstituentIsValuedCorrectly`.
2. **Stale-oracle arbitrage.** Minting at oracle NAV while the real price has moved lets a depositor
   take value from holders (profit ≈ D·(V_real − V_oracle)/(NAV + D)). Test shows +$33 on a $10k
   round trip at a 0.5% lag.
   *Fix, layered:* (a) in-kind deposit/redeem is oracle-free; (b) 100 bps entry fee that stays in the
   vault (beats a 0.5% lag: −$33.78 in the test); (c) `maxPriceAge`; (d) owner pause for USDC deposits.
   **Honest limit:** a 1% fee does *not* cover a 20% earnings-style gap (the test documents this), and
   `maxPriceAge` can't see a closed market because Chainlink equity feeds hold their last value.
   Pausing around earnings/open/close is the real control.
3. **No slippage protection / zero-share deposits.** `deposit` now takes `minSharesOut` and reverts on
   zero shares (the old code kept your USDC).
4. **One blocked asset bricks every redemption** (B20 policies / pauses can make transfers revert).
   *Fix:* `redeemSkipping(shares, mask)`; bit i skips token i, bit n skips idle USDC. Skipped slices
   stay in the vault.
5. **Smaller:** `SafeERC20` everywhere; duplicate / zero / USDC constituents rejected; max 32 tokens.

## New defaults to know about

- `depositFeeBps = 100` (max 500). Fee stays in the vault.
- `maxPriceAge = 0` (off). When you turn it on with Chainlink, use **≥ 26h** (equity feed heartbeat is 24h).
- `deposit(usdcIn, minSharesOut)`: callers should pass `previewDeposit(usdcIn)` minus tolerance.

## Not fixed (deliberately: M3 / needs your decisions)

- USDC deposits sit idle: no DEX rebalance yet, so `weightsBps` is informational.
- Owner is a single key; use a multisig before real funds.
- Real token decimals and the multiplier behaviour of B20 stocks are **unverified**. Check on a Base
  fork before mainnet. Do not apply the multiplier again if you use the total-return Chainlink feeds.
- No invariant/handler tests yet (worth adding: supply fully backed, in-kind never dilutes).
- Confirm Coinbase tokenized stocks are available to you in your jurisdiction before relying on them.
