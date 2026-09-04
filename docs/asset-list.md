# Asset List

How a market's collateral list is stored, read, updated and shared — and why it no longer lives inside the market contract.

> Reference contracts: [`asset-list/`](../contracts/asset-list/), [`interfaces/asset-list/`](../contracts/interfaces/asset-list/), [`CometWithExtendedAssetList`](../contracts/CometWithExtendedAssetList.sol), [`liquidation-module/`](../contracts/liquidation-module/).

---

## Table of Contents

1. [Overview](#1-overview)
2. [What It Was](#2-what-it-was)
3. [What It Is Now](#3-what-it-is-now)
4. [Encoding](#4-encoding)
5. [Contract Hierarchy](#5-contract-hierarchy)
6. [Problems Solved](#6-problems-solved)
7. [Deployment](#7-deployment)
8. [Updating the List](#8-updating-the-list)
9. [Integration](#9-integration)
10. [Invariants and Guards](#10-invariants-and-guards)
11. [Measurements](#11-measurements)
12. [Known Follow-ups](#12-known-follow-ups)

---

## 1. Overview

Every Comet market supports a base asset and up to 24 collateral assets. For each collateral the protocol needs to know its address, its price feed, its decimals, its three risk factors (borrow CF, liquidate CF, liquidation factor) and its supply cap. That set of records is the **asset list**.

The list is read constantly: on every collateral supply, transfer and withdraw, on every collateralization check, and several times per liquidation. It is also the thing governance changes most often — adding a collateral, adjusting a factor, raising a cap.

Those two facts pull in opposite directions. Reading wants the data as close to the executing code as possible; changing wants it in one place that can be rewritten without redeploying everything that reads it. The current design resolves that split: the data lives in **one contract with a stable address**, and the **decoding logic is inherited** by every consumer so that reads stay local.

---

## 2. What It Was

The list was compiled into the bytecode of a per-market `AssetList` contract:

```solidity
uint256 internal immutable asset00_a;
uint256 internal immutable asset00_b;
// ... 46 more
```

Twenty-four assets, two packed words each, 48 immutable variables. `getAssetInfo(i)` selected the right pair with a 24-branch `if` chain, then unpacked it. Comet held the contract's address in an immutable and called into it once per asset:

```solidity
function getAssetInfo(uint8 i) override public view returns (AssetInfo memory) {
    return IAssetList(assetList).getAssetInfo(i);
}
```

The `AssetList` was created inside Comet's constructor, through a factory reached via the extension delegate, and its address was then pushed into the liquidation module and the DEX adapter.

That shape had five consequences.

**The list was frozen in code.** Immutables are bytecode. Changing a single supply cap meant deploying a new `AssetList`, a new Comet implementation, and upgrading the proxy.

**The change did not propagate.** The liquidation module stored the `AssetList` address behind a one-shot `AlreadySet` guard, so a redeployed Comet implementation could not re-bind it — the new Comet's constructor reverted. In practice a collateral change required a new liquidation module as well.

**Every read crossed a contract boundary.** `getAssetInfoByAddress` walked the list with one `staticcall` per index; the module read the list three times per liquidation, once per collateral held.

**The same unpacking existed in several places.** Comet, the module and the view helper each reached the list through `IAssetList`, and every consumer paid the ABI cost of returning an eight-field struct across a call.

**It cost bytecode.** The 24-branch chain plus 48 inlined immutables made the `AssetList` runtime 2,887 bytes, and the encoder sat in Comet's constructor, inflating the initcode that `CometFactoryWithExtendedAssetList` has to carry.

---

## 3. What It Is Now

Three contracts, each with one job.

### `AssetListDecoder` — the read side, stateless

An abstract contract with no storage and no immutables. It knows how to turn a packed blob into `AssetInfo` structs and nothing else:

| Function | Purpose |
|---|---|
| `_numAssets(pointer)` | List length, derived from `extcodesize` |
| `_readAsset(pointer, i)` | One asset, unpriced |
| `_readAsset(pointer, i, mode)` | One asset, priced if it counts for that mode |
| `_readAssets(pointer)` | The whole list in a single copy |
| `_findAsset(pointer, asset)` | Lookup by address — one copy, then a memory scan |
| `_unpackAsset(i, a, b)` | The bit layout itself |
| `_getPrice(feed)` | The one definition of how the protocol prices an asset |

Because it holds no state, it can be inherited anywhere. Comet inherits it. The liquidation module inherits it. Neither pays a storage slot for the privilege, and there is exactly one copy of the bit layout in the repository.

### `AssetListRegistry` — the data, at a stable address

A standalone contract that owns the market's asset configuration — the collateral list and the base asset both. `baseToken`, `baseScale` and `decimals` are immutables (positions are denominated in the base asset, so they can never change); `baseTokenPriceFeed` is storage, replaceable by the governor, so a deprecated feed can be migrated without redeploying anything. The collateral list itself is **not** in storage. It is written into the runtime bytecode of a small data contract (the SSTORE2 pattern), and only that contract's address is stored.

An update deploys a new data contract and rewrites the pointer. The registry's own address never changes, so everything pointing at it keeps working.

### `AssetListBase` — Comet's view of it

An abstract contract Comet inherits. Its constructor takes only the registry address and copies `baseToken`, `baseScale` and `decimals` out of it into immutables — the registry stays the single source of truth, and Comet pays nothing to read them. `baseTokenPriceFeed()` is a read from the registry rather than an immutable, because the feed is replaceable. It also carries `getPrice` and implements `getAssetInfo`, `getAssetInfoByAddress` and `numAssets` on top of the decoder.

It declares **no storage**. That is deliberate: Comet's storage layout is shared with `CometExt` through `delegatecall`, and adding a slot on one side only would silently corrupt the other. Verified with `forge inspect`:

```
CometStorage                : baseSupplyIndex@0 … deactivatedCollaterals@8
CometWithExtendedAssetList  : baseSupplyIndex@0 … deactivatedCollaterals@8
CometExtAssetList           : baseSupplyIndex@0 … deactivatedCollaterals@8
```

Because the registry address is an immutable, it lives in the implementation's code, so a proxy needs nothing seeded and no migration call.

### The read path

```mermaid
flowchart LR
    Comet[Comet] -->|assetsPointer| Registry[AssetListRegistry]
    Module[Liquidation Module] -->|getMarketInfo| Registry
    Registry -.->|address of| Blob[(Data contract<br/>packed list in bytecode)]
    Comet -->|EXTCODECOPY + local decode| Blob
    Module -->|EXTCODECOPY + local decode| Blob
```

One external call fetches the pointer. Everything after that is `EXTCODECOPY` and arithmetic in the reader's own execution frame.

---

## 4. Encoding

Unchanged from the previous implementation — the same two words per asset, so a decoded `AssetInfo` is bit-for-bit identical to what the old `AssetList` returned.

**Data contract layout**

| Offset | Content |
|---|---|
| `0` | `0x00` (`STOP`), so the blob can never be executed |
| `1 + i*64` | `word_a` of asset `i` |
| `1 + i*64 + 32` | `word_b` of asset `i` |

**`word_a`**

| Bits | Field |
|---|---|
| 0–159 | asset address |
| 160–175 | borrow collateral factor, 4 decimals |
| 176–191 | liquidate collateral factor, 4 decimals |
| 192–207 | liquidation factor, 4 decimals |

**`word_b`**

| Bits | Field |
|---|---|
| 0–159 | price feed address |
| 160–167 | asset decimals |
| 168–231 | supply cap, in whole units |

Factors are descaled to four decimals on write and rescaled on read; `scale` is derived from `decimals`. The validation applied before anything is packed — price feed decimals, token decimals, `BCF < LCF < LF ≤ 1e18`, and the repeat of those checks after descaling — is carried over unchanged into `AssetListRegistry._packAsset`.

---

## 5. Contract Hierarchy

```
CometConfiguration ─┐
CometStorage ───────┼─→ CometCore ─→ CometMainInterface ─┐
CometMath ──────────┘                                    ├─→ AssetListBase ─→ CometWithExtendedAssetList
                                       AssetListDecoder ─┘

AssetListDecoder ─→ AssetListRegistry            (standalone, holds the data)
AssetListDecoder ─→ SeizureCalculations ─→ CoreLiquidationModule ─→ LiquidationModule
```

Declarations, in order:

| Contract | Kind | State |
|---|---|---|
| `asset-list/AssetListDecoder` | `abstract` | none |
| `asset-list/AssetListRegistry` | concrete, standalone | `governor`, `assetsPointer`, `baseTokenPriceFeed` (+ base token immutables) |
| `asset-list/AssetListBase` | `abstract`, inherited by Comet | none (immutables only) |
| `interfaces/asset-list/IAssetListRegistryErrors` | `interface` | errors |
| `interfaces/asset-list/IAssetListRegistryEvents` | `interface` | events |
| `interfaces/asset-list/IAssetListRegistry` | `interface` | extends both of the above, declares `MarketInfo` |

`AssetListBase` sits between `CometMainInterface` and Comet, so `getAssetInfo`, `getAssetInfoByAddress`, `numAssets`, `assetList`, `baseToken`, `baseTokenPriceFeed`, `baseScale`, `decimals` and `getPrice` are all satisfied there rather than in the market contract.

---

## 6. Problems Solved

**Governance.** Changing a collateral was a redeploy of the market implementation, the asset list and — because of the module's one-shot binding — the liquidation module. It is now one call to `AssetListRegistry.setAssetList`, made by the same timelock that owns the Configurator. Nothing is redeployed and nothing is upgraded.

**Propagation.** Comet and the liquidation module read the same registry, so they cannot disagree about the list. Previously the module cached the list address, `numAssets` and `baseScale`; an appended collateral would have been invisible to liquidations. `numAssets` is now derived from the blob on every read and the base asset is read from the registry, so there is nothing left to go stale.

**Modularity.** The list is a component with its own address, its own owner and its own interface, consumable by anything — the market, the module, the view helper, off-chain tooling — without any of them owning it.

**Duplicated code.** The bit layout existed implicitly in every consumer that decoded an `AssetInfo`. It now exists once, in `AssetListDecoder`, and is shared by inheritance rather than by copying.

**Scalability.** The 24-asset ceiling was structural: 48 immutables and 24 hand-written branches. It is now a single constant checked at write time, bounded only by the width of `UserBasic.assetsIn` (16 bits) plus `UserBasic._reserved` (8 bits). Adding assets is appending bytes to a blob.

**Read cost inside a walk.** `getAssetInfoByAddress` was a `staticcall` per index; it is now one copy of the list and a memory scan. The liquidation module made three passes over the account's collaterals, one call each; it now takes everything it needs in a single `getMarketInfo()` and decodes locally.

**Bytecode.** The encoder and its validation left Comet's constructor for the registry, cutting Comet's initcode and, with it, the initcode `CometFactoryWithExtendedAssetList` embeds.

**Storage risk.** The alternative — putting the list in Comet's storage — would have required appending slots to a layout shared with `CometExt` via `delegatecall`, and seeding them through a migration call on every existing proxy, with the market seeing an empty asset list in between. Keeping the data behind an immutable pointer avoids that entirely.

---

## 7. Deployment

The registry is a market-level dependency, like the extension delegate and the liquidation module: it is deployed **before** Comet and its address is passed in `Configuration.assetListRegistry`. A zero address reverts the constructor — there is no implicit fallback that would quietly create a second, divergent list.

### New market

1. Deploy `AssetListRegistry(governor, baseToken, baseTokenPriceFeed, assetConfigs)`. `governor` must be the timelock that owns the Configurator.
2. Deploy the DEX adapter and the liquidation module.
3. Deploy `CometExtAssetList`.
4. Deploy the Comet implementation through `CometFactoryWithExtendedAssetList`, with `Configuration.assetListRegistry` set to the registry from step 1. The constructor cross-checks `config.baseToken` against the registry and binds the module to it via `setAssetList`.
5. Deploy the proxy, point it at the implementation, call `initializeStorage`.

### Existing market

1. Deploy `AssetListRegistry` with the market's current base asset and its **current** asset configs, **in the same order**. The index of an asset is the bit position of that asset in every account's `UserBasic.assetsIn`; a different order silently rebinds every borrower's collateral to a different token. This is the one step of the migration with no second chance.
2. Deploy a new Comet implementation with `Configuration.assetListRegistry` pointing at it.
3. Upgrade the proxy.

⚠️ **The existing liquidation module cannot be re-bound.** `CoreLiquidationModule.setAssetList` accepts a repeat call only with identical values; the old module is bound to the old `AssetList` address, so the new Comet's constructor reverts with `AlreadySet`. Until a governor-gated re-bind exists, migrating an existing market means deploying a new liquidation module alongside the registry.

---

## 8. Updating the List

```solidity
// called by the governor (the Configurator's timelock)
registry.setAssetList(fullNewList);
```

The argument is the **complete** list, not a delta: the unchanged prefix plus whatever is being changed or appended.

What may change for an already listed asset: price feed, borrow CF, liquidate CF, liquidation factor, supply cap. De-listing is done by zeroing the factors, following the existing rules (both CFs zero = fully de-listed; `borrowCF = 0, liquidateCF > 0` = soft de-list).

What may not change: the asset address at an index, and the number of assets may not decrease. Both are rejected on chain — see [Invariants and Guards](#10-invariants-and-guards).

The update deploys a new data contract, moves the pointer and emits `AssetListUpdated(oldPointer, newPointer, numAssets)`. From the next call onward, Comet, the liquidation module and the view helper all read the new list. Nothing else is touched.

### Replacing the base price feed

```solidity
registry.setBaseTokenPriceFeed(newFeed);
```

Also governor-only, also effective immediately for Comet and the module. The new feed must report 8 decimals. This is the one piece of base-asset configuration that can change; the token itself and its scale are immutables, because every position in the market is denominated in them.

Two things to keep in mind when using it:

- Lowering a borrow collateral factor can make existing positions immediately liquidatable. This was equally true of the old redeploy path, but a single call makes it a routine operation — treat it as a risk parameter change, not a config edit. Replacing the base price feed is the same category, only sharper: a wrong base price liquidates the whole market.
- Appending a collateral does not create a DEX route for it. The adapter is configured separately.

---

## 9. Integration

### In-protocol consumers

Inherit `AssetListDecoder`, fetch the pointer once, decode locally:

```solidity
address pointer = registry.assetsPointer();      // one external call
uint8 n = _numAssets(pointer);                   // from extcodesize
for (uint8 i; i < n; ++i) {
    AssetInfo memory asset = _readAsset(pointer, i);
    ...
}
```

This is what `Comet._getCollaterizedLiquidity` does. The rule is: **fetch the pointer once per operation, never once per asset.** `_getLiquidity` takes the pointer as a parameter for exactly this reason.

Consumers that also need the base asset should take everything in one call instead:

```solidity
IAssetListRegistry.MarketInfo memory market = assetList.getMarketInfo();
// market.assetsPointer, market.numAssets, market.baseScale, market.basePrice
```

`getMarketInfo()` is what `_computeSeizurePlan`, `isLiquidatable` and `_dexLiquidate` use. It replaces four separate reads — pointer, length, base scale, base price — with one, measured at 3,538 gas against 5,362.

### Pricing collateral

Which collateral factor decides whether an asset is worth pricing is not one rule — it depends on what the caller is doing. A **soft de-listed** asset (`borrowCF == 0`, `liquidateCF > 0`) has no borrowing power but still counts toward the liquidation threshold while it winds down. Getting that backwards makes the protocol seize collateral it has just declared worthless.

That rule lives in the decoder, gated by a mode, instead of being restated at each call site. Since both walks already inherit the decoder, it costs no extra call:

```solidity
AssetInfo memory asset = _readAsset(pointer, i, PriceMode.Borrow);   // or .Liquidation
if (asset.price == 0) continue;                                      // does not count here
```

- `AssetInfo.price` is filled only by this read. The plain `_readAsset(pointer, i)` and the registry's public getters leave it at zero rather than paying for an oracle call, so a zero there is never a market price.
- A **zero** price means the asset was deliberately not priced: the mode's factor is zero. The caller skips it without repeating the factor test.
- A feed that returns a non-positive answer **reverts**. Zero never stands in for a broken oracle, so a dead feed can never silently drop a live position out of the liquidity sum and make the borrower liquidatable.
- An asset with a zero factor never reaches an oracle at all, so a dead feed on an asset nobody counts cannot paralyse solvency checks — the property the old per-call-site skips existed to provide.

`Comet._getCollaterizedLiquidity` uses `PriceMode.Borrow`; `SeizureCalculations._getLiquidity` picks the mode from its `liquidation` flag and reuses the first pass's prices on the second.

⚠️ `getMarketInfo()` reads the base price feed, so it reverts if that feed is broken. That is correct for the liquidation paths, which cannot proceed without a base price anyway, but it means anything that only needs the collateral list must use the individual getters rather than this one.

### External consumers

Call the registry directly — `getAssetInfo(uint8)`, `getAssetInfos()`, `getAssetInfoByAddress(address)`, `numAssets()`. `getAssetInfos()` returns the whole list from a single `EXTCODECOPY` and is the right choice for anything that walks it.

### Backwards compatibility

- `Comet.assetList()` returns the registry address, so anything resolving the list through the market keeps working.
- The registry implements `getAssetInfo(uint8)` and `numAssets()`, which is the whole of `IAssetList` — existing consumers of that interface need no change.
- The decoded `AssetInfo` is unchanged, field for field.

---

## 10. Invariants and Guards

| Invariant | Why | Enforcement |
|---|---|---|
| The asset at an index never changes | The index **is** the bit position in `UserBasic.assetsIn`; changing it rebinds every borrower's collateral | `AssetIndexReused(index)` |
| The list never shrinks | Same reason: removing an entry shifts the meaning of every later bit | `AssetListShrunk()` |
| At most 24 assets | `assetsIn` is 16 bits plus 8 bits of `_reserved` | `TooManyAssets()` |
| Only the governor may write | The list controls collateral factors on a live market | `Unauthorized()` |
| Factors stay ordered: `BCF < LCF < LF ≤ 1e18` | Borrow power must never exceed liquidation coverage | `BorrowCFTooLarge()`, `LiquidateCFTooLarge()`, `LiqPenaltyTooHigh()`, re-checked after descaling |
| Price feed has 8 decimals, token decimals match config | Prices and scales are assumed, not read, at use time | `BadDecimals()` |
| The base price feed has 8 decimals and is non-zero | Prices are assumed, not checked, at use time | `BadDecimals()`, `ZeroAddress()` |
| The base token and its scale never change | Every position in the market is denominated in them | Immutables on the registry |
| A zero price means "skipped", never "broken feed" | A zero standing in for a failed oracle would drop live collateral out of the liquidity sum | `BadPrice()` inside `_getPrice` |
| The blob is not executable | It is deployed code | Leading `STOP` byte |

De-listing is deliberately **not** deletion. An asset stays at its index forever; setting its factors to zero removes its borrowing power and, at `liquidationFactor = 0`, makes it non-seizable, without disturbing anyone's `assetsIn`.

---

## 11. Measurements

Foundry profile (`via_ir`, `optimizer_runs = 1`), 24 collateral assets.

**Gas**

| Operation | Before | After |
|---|---|---|
| `getAssetInfoByAddress`, worst case | ~96,700 (24 staticcalls) | **10,493** |
| `getAssetInfo(i)` | ~9,300 | **7,398** |
| Pointer + length + base scale + base price | 5,362 (four reads) | **3,538** (`getMarketInfo()`) |
| `isBorrowCollateralized`, 3 of 24 collaterals held | — | **30,956** |
| `setAssetList`, 24 assets | n/a — required a redeploy | **449,595** |

Asset-data calls per liquidation dropped from `3 × (collaterals held by the account)` to **one**.

**Size**

| Contract | Runtime | Initcode |
|---|---|---|
| `AssetListRegistry` | 4,326 | 6,639 |
| Data contract, 24 assets | 1,537 | — |
| `CometWithExtendedAssetList` | 21,655 | 24,593 |
| `LiquidationModule` | 12,743 | 14,121 |

Comet's runtime grew by 616 bytes against the pre-change baseline of 21,039, leaving 2,921 bytes of EIP-170 margin, and `CometFactoryWithExtendedAssetList` sits at −1,351 (it was already −1,033 before any of this). See [Known Follow-ups](#12-known-follow-ups).

**Trade-off.** A single asset read costs roughly 1,400 gas more than it would with the list compiled into Comet's own bytecode: that is the `staticcall` to the registry. It is paid once per operation, not once per asset, and it is what buys the stable address.

---

## 12. Known Follow-ups

1. **`setAssetList` on the liquidation module has no access control.** It is `public` with no modifier and is one-shot. Anyone can call it on a freshly deployed module before Comet's constructor does and bind it to a hostile registry, bricking the deployment. Pre-existing, and worth fixing with the re-bind path below.
2. **No governor-gated re-bind on the module**, which is what forces a new module when migrating an existing market (see [Deployment](#7-deployment)).
3. **The Configurator still owns `assetConfigs`.** Its asset setters write to a struct nobody reads any more; they must be re-pointed at the registry, or the market has two sources of truth again.
4. **DEX adapter routes are bound once** by asset count, so an appended collateral has no route until the adapter is reconfigured.
5. **`CometFactoryWithExtendedAssetList` still exceeds EIP-170** by 1,351 bytes, and Comet itself is down to 2,921 bytes of margin. The factory was already over the limit (−1,033) before this work; this work widened the gap. Moving the external-only pause and deactivation getters into `CometExt`, which has ~15 KB of headroom and is already reached through Comet's fallback, measured at 689 bytes recovered and is the obvious first cut.
6. **`Configuration` gained a field** (`assetListRegistry`) and its `baseTokenPriceFeed` is no longer read by Comet — the registry is authoritative. Deployment scripts and the Hardhat suite need updating.
