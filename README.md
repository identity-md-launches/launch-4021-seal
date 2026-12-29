# Seal (SEAL) — a standard token with a fixed 3% IMD swap fee hook

Two contracts, both deployed by the IMD launch factory:

| Contract | File | What it is |
| --- | --- | --- |
| `Seal` | `src/Seal.sol` | Plain ERC-20, 18 decimals, 1,000,000,000 SEAL minted once to its deployer. No tax, owner, mint, pause or list. |
| `SealFeeHook` | `src/SealFeeHook.sol` | Uniswap v4 hook for the SEAL/IMD pool. Its only job: take 3% of every swap, in IMD, and let anyone pay it out to one fixed wallet. |

Nothing has to be set after deployment. There is no owner, admin, pause, blacklist, cooldown, limit,
upgrade path or setter anywhere, and no function that could add one.

## What the hook does

**Fee.** 3% (`FEE_BPS = 300`, a constant) of the IMD side of every swap, always collected in IMD:

| Swap | The 3% is taken from | Result |
| --- | --- | --- |
| Buy, exact input (pay `A` IMD) | the IMD paid | fee = 3% of `A`; the pool swaps the other 97% |
| Buy, exact output (receive `Y` SEAL) | added to the IMD paid | buyer receives exactly `Y`; pays the pool's price `X` plus `X × 3/97`, which is 3% of the total |
| Sell, exact input (pay `S` SEAL) | the IMD proceeds | pool pays `G` IMD; fee = 3% of `G`; seller receives 97% |
| Sell, exact output (receive `Y` IMD) | the IMD proceeds | seller receives exactly `Y`; the pool pays `Y × 100/97` and the difference, 3% of it, is the fee |

So in every case the fee is 3% of the larger IMD figure: what a buyer pays in total, or what the pool
pays out on a sell. It is never taken in SEAL. All divisions round down, in the trader's favour, so a
swap moving fewer than 34 wei of IMD pays no fee at all (and still goes through).

**Partial fills.** When a swap stops early (a price limit, or the pool running out of liquidity), the fee
is 3% of what actually filled, not of what was requested. For the two swap shapes where IMD is the
"unspecified" currency the hook charges in `afterSwap` from the amounts the pool really moved. For the
other two (exact-input buy, exact-output sell) Uniswap v4 only lets a hook touch that side in
`beforeSwap`, before the result is known, so the hook first dry-runs the pool swap (`simulateSwap`, which
always reverts and changes nothing) and charges on the amount the pool will really move. If the dry run
cannot finish, the real swap is about to fail the same way and the hook just keeps the fee computed from
the request; it never reverts because of the dry run.

**Where fees sit.** Each fee is booked to the hook as an ERC-6909 IMD claim on the PoolManager
(`poolManager.mint`). That needs no token transfer and no PoolManager balance, so fee collection cannot
make a swap revert — including the very first buy, when the pool was seeded with SEAL only and the
PoolManager holds no IMD. `pendingFees()` reads the amount.

**claim().** Anyone may call it, with no arguments. It burns the hook's whole IMD claim and has the
PoolManager transfer that IMD straight to `CREATOR = 0xfA04F15c8C5b9C8d6B80c968Dc0523365C623dB3`, a
constant. There is no other way for value to leave the hook and no parameter that could redirect it.
The IMD never passes through the hook's own token balance.

**Never blocks a trade.** The swap callbacks read only the pool key and the swap's own parameters. They
ignore `hookData`, the caller, the time and every outside contract except the PoolManager. No oracle, no
allowlist, no state that has to be set first. The hook has no liquidity or donate callbacks, so adding
and removing liquidity, and the factory's fee collection (a zero liquidity change), never reach it.

**One pool.** `beforeInitialize` binds the hook to the first pool initialized on it, which must have
IMD as one of its two currencies, and refuses every later pool. The factory deploys the hook and opens
the pool in one transaction, so that first pool is the launch pool. The hook does not check the LP fee
or tick spacing.

## Deployment parameters (for the manifest step)

No `launch.json` is included; these are the values it needs.

| Item | Value |
| --- | --- |
| Token contract | `Seal` (`src/Seal.sol`), no constructor arguments, name `Seal`, symbol `SEAL`, 18 decimals, supply `1000000000000000000000000000` |
| Hook contract | `SealFeeHook` (`src/SealFeeHook.sol`) |
| Hook constructor argument 1 | `IPoolManager poolManager_` → `"$poolManager"` |
| Hook constructor argument 2 | `address imd_` → `0xd34a99bc0f67ae1bbd63c660e6d0b0dd03e263b7` (IMD on Ethereum, the pool's paired currency) |
| Hook flags (address bits) | `0x20CC` = `beforeInitialize`, `beforeSwap`, `afterSwap`, `beforeSwapReturnDelta`, `afterSwapReturnDelta` |
| Pool | paired currency IMD, `fee` 12500, `tickSpacing` 60, `initialPrice` `"79228162514264337593543950336"` |
| Chain | Ethereum (1) |

The hook takes no `$owner`, `$factory`, `$token` or `$launchNumber`: it has no owner, accepts
initialization from whoever opens the first pool, and reads the launch token from the pool key. The
constructor makes no external call and only rejects zero addresses. The fee recipient is a constant in
the source, not an argument, so no manifest value can change it.

Compiler: solc 0.8.26, EVM `cancun`, optimizer on (800 runs), `bytecode_hash = "none"`, no `via_ir`.
Runtime size: `SealFeeHook` about 7.4 kB, `Seal` about 1.8 kB.

### After launch

Nothing to configure. The only action anyone ever takes is calling `claim()`.

## Callbacks, and which were added beyond the brief

The brief asks only for the fee. The hook enables:

- `beforeSwap` + `beforeSwapReturnDelta`, `afterSwap` + `afterSwapReturnDelta` — needed to take the fee
  from the IMD side for all four swap shapes.
- `beforeInitialize` — added because IMD launches require an initialization callback, and used to bind
  the hook to its one pool. It only accepts the PoolManager as caller.

Configuration record, in the OpenZeppelin Wizard's shape:

```json
{
  "hook": "BaseHook",
  "name": "SealFeeHook",
  "pausable": false,
  "currencySettler": false,
  "safeCast": false,
  "transientStorage": false,
  "shares": { "options": false },
  "permissions": {
    "beforeInitialize": true,
    "afterInitialize": false,
    "beforeAddLiquidity": false,
    "beforeRemoveLiquidity": false,
    "afterAddLiquidity": false,
    "afterRemoveLiquidity": false,
    "beforeSwap": true,
    "afterSwap": true,
    "beforeDonate": false,
    "afterDonate": false,
    "beforeSwapReturnDelta": true,
    "afterSwapReturnDelta": true,
    "afterAddLiquidityReturnDelta": false,
    "afterRemoveLiquidityReturnDelta": false
  },
  "inputs": {},
  "access": "none",
  "info": { "license": "MIT" }
}
```

The hook is written directly against v4-core's `IHooks` rather than a base contract: no access control
module, no settler library (it only mints, burns and takes on the PoolManager), and casts are bounded
by capping amounts to the largest value a v4 delta can carry.

## Assumptions and decisions

1. **Fees stay in IMD.** IMD launches normally sell a hook fee for ETH inside the swap. The brief says
   otherwise — collect in IMD, hold in the hook, pay out through `claim` — so nothing is converted.
2. **"3% of every buy and sell"** is read as 3% of the gross IMD amount, as in the table above. The pool's
   own 1.25% LP fee (the launch policy's, paid to liquidity providers) is separate and comes on top;
   the hook neither takes nor changes it.
3. **Rounding** is always down. Dust swaps under 34 wei of IMD are free.
4. **"Held in the hook"** means held as the hook's ERC-6909 claim on the PoolManager, not as an ERC-20
   balance. This is what guarantees collection cannot revert, and it avoids ever transferring IMD to
   the hook.
5. **Liquidity is not charged**, as the brief requires. A consequence: someone providing liquidity in a
   narrow range (a "range order") trades without paying the hook fee. That is inherent in the rule.
6. **The token is the launch's standard token.** The brief's "no tax inside the token" matches it; the
   supply, decimals and mint-to-deployer are the launch policy's.

## Known limits

- **Extra gas on two swap shapes.** Measured against the same swap on a pool with no hook, each swap
  starting from cold storage: about 22k more gas for exact-input sells and exact-output buys (charged in
  `afterSwap`), and about 55k more for exact-input buys and exact-output sells, where the dry run costs
  roughly one extra pool swap. `claim()` costs about 78k.
- **Selling before anyone has bought.** The launch pool starts with SEAL only. A sell at that point has
  no IMD to be paid with: v4 fills nothing and (with no price limit) moves the price to the bound. The
  hook charges nothing and does not revert; a router's own minimum-output check will reject it. This is
  the pool's behaviour, not the hook's.
- **One absurd request reverts.** An exact-output sell asking for an amount within about 2^123 wei of
  `type(int256).max` overflows inside the PoolManager when the fee is added to it. No token has such a
  supply, routers cannot express it (their amounts are `uint128`), and the same order with any smaller
  amount, including `type(int128).max`, works. Waiving the fee there would let any sell avoid it.
- **`claim()` cannot be called from inside another PoolManager unlock** (it opens its own). Call it as a
  plain transaction.
- **IMD sent to the hook address by mistake** as a plain ERC-20 transfer is not recoverable; the hook
  only pays out its PoolManager claim.
- **If IMD itself ever refused transfers to the creator wallet**, `claim()` would revert and the fees
  would stay pending. Trading would be unaffected.

## Operational responsibilities

- **Creator (0xfA04…3dB3):** receives IMD whenever anyone calls `claim()`. No key is needed to operate
  the hook and none can change it. The wallet must stay able to receive IMD.
- **Anyone:** may call `claim()` at any time; it costs gas and pays only the creator.
- **IMD (launch):** deploys both contracts through the factory, mining the hook address for flags
  `0x20CC`, opens the pool and seeds it. The factory's LP fee collection is untouched by the hook.
- **Nobody** can pause, reconfigure, upgrade or withdraw from the hook in any other way.

Events to watch: `PoolBound(poolId, token)` once at launch, `FeeCollected(buy, amount)` on every
fee-bearing swap, `FeesClaimed(amount)` on every payout.

## Tests

```
forge build
forge test
forge fmt --check
```

92 tests, all offline, no environment variables, no `ffi`, no file access: 8 for the token, 41 for the
hook under each currency ordering (unit and fuzz), and an invariant run of three invariants under each
ordering. The
suite deploys its own PoolManager and performs the launch as the factory does: token minted to the
deployer, hook deployed by CREATE2 at an address mined for its flags, pool opened at the policy's price
(2,500 IMD for the whole supply) with fee 12500 and spacing 60, 80% of the supply seeded as SEAL only.
Every hook test runs twice, with IMD as `currency0` and as `currency1`, because the token's address is
not known before launch.

A second pool with the same tokens, price and liquidity but **no hook** runs beside it as a control.
Each trade is made on both, so the tests assert the fee to the wei and that nothing else differs.

| Requirement | Tests (`test/SealFeeHook.t.sol`) |
| --- | --- |
| Fresh wallet buys then sells everything through the router, empty hookData | `test_router_freshWalletBuysThenSellsEverything`, `test_router_exactOutputBuyAndSell`, `test_router_hookDataIsIgnored`, `test_router_slippageCheckStillApplies` |
| Exact-input and exact-output, both directions | `test_buyExactInput_…`, `test_buyExactOutput_…`, `test_sellExactInput_…`, `test_sellExactOutput_…` |
| Tiny and large amounts | `test_tinyAmounts_everySwapShapeGoesThrough`, `test_largeAmounts_buyAndSell`, `test_unboundedAmounts_swapToThePriceLimit` |
| Partial fills | `test_partialFill_*` (four shapes), `testFuzz_buyExactInput`, `testFuzz_sellExactOutput` |
| Fee exactly 3%, in IMD | all of the above, plus `test_feesAreHeldAsImdClaimsNeverAsTokens` and the fuzz tests |
| First sell needs no configuration | `test_firstSellAfterLaunch_needsNoConfiguration`, `test_firstSwapEverIsASell`, `test_sellBeforeAnyBuy_fillsNothingAndDoesNotRevert` |
| Fee collection cannot revert a swap; fresh and funded PoolManager | `test_buyExactInput_feeIsThreePercentOfTheInput` (manager holds no IMD), `test_buyOnAManagerAlreadyHoldingImd` |
| claim pays only the creator | `test_claim_*`, `testFuzz_claimPaysOnlyTheCreator`, `test_conservation_feesNeverComeOutOfLiquidity` |
| No fee on liquidity; factory collects its LP fees | `test_addingAndRemovingLiquidityPaysNoHookFee`, `test_factoryCollectsItsLpFeesInFull` |
| No owner or admin; fixed rate and recipient | `test_noAdminSurfaceExists`, `test_rateRecipientAndAddressesAreFixed` |
| Initialization and unauthorized calls (failure cases) | `test_initializationBindsTheLaunchPool`, `test_noSecondPoolCanAttachToTheHook`, `test_poolWithoutImdIsRefused`, `test_callbacksRefuseEveryCallerButThePoolManager`, `test_unusedCallbacksAreNotImplemented`, `test_constructorRefusesZeroAddresses` |
| Token | `test/Seal.t.sol` |
| Random sequences of trades and claims | `test/SealFeeHook.invariant.t.sol` |

**The router.** `test/utils/TestV4Router.sol` is Uniswap's own `V4Router` from v4-periphery, unmodified,
behind a minimal entry point. `V4Router` is the swap engine inside Uniswap's Universal Router; the test
entry point pulls the caller's input up front and settles from its own balance (the Universal Router's
`payerIsUser = false` path) instead of going through Permit2. `test/utils/PoolHarness.sol` is a wallet
that calls the PoolManager directly with its own price limits, as aggregators and bots do.

**Mainnet rehearsal (not part of the suite).** Because the suite must run offline, the real router is
not in it. During development the same contracts were run once against a fork of Ethereum mainnet
(block 26,735,307 or later) with the real PoolManager, the real IMD token, Permit2 and Uniswap's
deployed Universal Router (`0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af`): an exact-input buy, an
exact-output buy, an exact-output sell and a sell of the full balance, all with empty hookData, then
`claim()`, which moved real IMD from the PoolManager to the creator wallet. All passed. This assumes the
"normal IMD swap interface" routes through the Universal Router; if it uses a different router, the
hook is indifferent to the caller, but that router has not been exercised here.

## Security notes

Checked against the Uniswap v4 hook checklist:

- Every callback and `unlockCallback` require `msg.sender == poolManager`; `simulateSwap` requires the
  hook itself and always reverts.
- `beforeSwapReturnDelta` is used only to take the fee: the returned delta is never more than 3.1% of
  the swap and always equals the claim minted in the same call, so the hook's deltas net to zero on
  every path.
- No loops, no storage writes in swaps, no external calls other than the PoolManager.
- No `delegatecall`, `selfdestruct`, proxy or library linking; the token's code has none either.
- `claim()` burns before it takes, and its callback carries no instructions.

Passing tests are not an audit. The hook handles other people's trades and should get an independent
adversarial review before launch.

## Dependencies

Vendored under `lib/` as ordinary files (sources and licences only, no submodules):

| Library | Version |
| --- | --- |
| Uniswap v4-core | `59d3ecf53afa9264a16bba0e38f4c5d2231f80bc` |
| Uniswap v4-periphery (router and helpers used by tests) | `1e1d8e9a8cc18ff82c88754e02f7740e83f11b73` |
| permit2 | `cc56ad0f3439c502c246fc5cfcc3db92bb8b7219` |
| solmate | `4b47a19038b798b4a33d9749d25e570443520647` |
| OpenZeppelin Contracts | v5.1.0 |
| forge-std | `bf647bd6046f2f7da30d0c2bf435e5c76a780c1b` |

The deployed contracts import only MIT-licensed v4-core interfaces, types and libraries, and
OpenZeppelin's `ERC20`. `PoolManager` (BUSL-1.1) is used in tests only. The vendored `V4Router` is newer
than the one inside the deployed Universal Router (it adds a per-hop price check and treats an
under-filled exact-output swap as an error); the hook behaves the same under both.
