// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.15;

import "forge-std/Test.sol";

import { AssetList } from "@comet-contracts/AssetList.sol";
import { AssetListRegistry } from "@comet-contracts/asset-list/AssetListRegistry.sol";
import { AssetListDecoder } from "@comet-contracts/asset-list/AssetListDecoder.sol";
import { CometConfiguration } from "@comet-contracts/CometConfiguration.sol";
import { ICometData } from "@comet-contracts/interfaces/ICometData.sol";
import { FaucetToken } from "@comet-contracts/test/FaucetToken.sol";
import { IERC20Metadata } from "@comet-contracts/IERC20Metadata.sol";
import { SimplePriceFeed } from "@comet-contracts/test/SimplePriceFeed.sol";
import { CometHarnessExtendedAssetList } from "@comet-contracts/test/CometHarnessExtendedAssetList.sol";
import { IAssetListRegistry } from "@comet-contracts/interfaces/asset-list/IAssetListRegistry.sol";
import { IAssetListRegistryErrors } from "@comet-contracts/interfaces/asset-list/IAssetListRegistryErrors.sol";
import { SeizureCalculations } from "@comet-contracts/liquidation-module/SeizureCalculations.sol";
import { CoreLiquidationModule } from "@comet-contracts/liquidation-module/CoreLiquidationModule.sol";

/// @dev Exposes the decoder's mode-aware read, which is what both liquidity walks use.
contract DecoderHarness is AssetListDecoder {
    function readAsset(address pointer, uint8 i) external view returns (ICometData.AssetInfo memory) {
        return _readAsset(pointer, i);
    }

    function readAsset(address pointer, uint8 i, ICometData.PriceMode mode) external view returns (ICometData.AssetInfo memory) {
        return _readAsset(pointer, i, mode);
    }
}

contract MockLiquidationModule {
    address public assetList;
    uint8 public numAssets;

    function setAssetList(address assetList_, uint8 numAssets_, address) external {
        assetList = assetList_;
        numAssets = numAssets_;
    }
}

/// @notice The collateral list lives in AssetListRegistry, a separately deployed contract with a stable
///         address that Comet and the liquidation module both read. Comet keeps only the registry
///         address, as an immutable, and decodes the packed list locally.
contract AssetListTest is Test {
    address governor = makeAddr("governor");

    function _configs(uint8 n) internal returns (CometConfiguration.AssetConfig[] memory configs) {
        configs = new CometConfiguration.AssetConfig[](n);
        for (uint8 i; i < n; ++i) {
            uint8 decimals_ = uint8(6 + (i % 13)); // 6..18
            configs[i] = CometConfiguration.AssetConfig({
                asset: address(new FaucetToken(0, "TOKEN", decimals_, "TKN")),
                priceFeed: address(new SimplePriceFeed(int256(1e8) * int256(uint256(i + 1)), 8)),
                decimals: decimals_,
                borrowCollateralFactor: 0.70e18 + uint64(i) * 0.001e18,
                liquidateCollateralFactor: 0.80e18 + uint64(i) * 0.001e18,
                liquidationFactor: 0.90e18 + uint64(i) * 0.001e18,
                supplyCap: uint128(1_000_000 + i) * uint128(10 ** decimals_)
            });
        }
    }

    function _registry(CometConfiguration.AssetConfig[] memory configs) internal returns (AssetListRegistry) {
        return new AssetListRegistry(
            governor,
            address(new FaucetToken(0, "BASE", 6, "BASE")),
            address(new SimplePriceFeed(1e8, 8)),
            configs
        );
    }

    function _comet(address registry) internal returns (CometHarnessExtendedAssetList) {
        CometConfiguration.Configuration memory config;
        config.governor = governor;
        config.pauseGuardian = governor;
        config.baseToken = IAssetListRegistry(registry).baseToken();
        config.extensionDelegate = address(this);
        config.storeFrontPriceFactor = 0.5e18;
        config.trackingIndexScale = 1e15;
        config.baseMinForRewards = 1e6;
        config.baseBorrowMin = 1e6;
        config.liquidationModule = address(new MockLiquidationModule());
        config.assetListRegistry = registry;
        return new CometHarnessExtendedAssetList(config);
    }

    function _assertSameInfo(ICometData.AssetInfo memory a, ICometData.AssetInfo memory b) internal {
        assertEq(a.offset, b.offset, "offset");
        assertEq(a.asset, b.asset, "asset");
        assertEq(a.priceFeed, b.priceFeed, "priceFeed");
        assertEq(a.scale, b.scale, "scale");
        assertEq(a.borrowCollateralFactor, b.borrowCollateralFactor, "bcf");
        assertEq(a.liquidateCollateralFactor, b.liquidateCollateralFactor, "lcf");
        assertEq(a.liquidationFactor, b.liquidationFactor, "lf");
        assertEq(a.supplyCap, b.supplyCap, "supplyCap");
    }

    /// @dev Every list length, every asset, every field, both lookup paths, against the packing of the
    ///      previously deployed standalone AssetList.
    function test_matchesStandaloneAssetList() public {
        for (uint8 n; n <= 24; ++n) {
            CometConfiguration.AssetConfig[] memory configs = _configs(n);
            AssetList legacy = new AssetList(configs);
            AssetListRegistry registry = _registry(configs);
            CometHarnessExtendedAssetList comet = _comet(address(registry));

            assertEq(comet.numAssets(), legacy.numAssets(), "numAssets");
            assertEq(registry.numAssets(), legacy.numAssets(), "registry numAssets");
            assertEq(comet.assetList(), address(registry), "assetList points at registry");

            for (uint8 i; i < n; ++i) {
                ICometData.AssetInfo memory expected = legacy.getAssetInfo(i);
                _assertSameInfo(comet.getAssetInfo(i), expected);
                _assertSameInfo(comet.getAssetInfoByAddress(configs[i].asset), expected);
                _assertSameInfo(registry.getAssetInfo(i), expected);
                _assertSameInfo(registry.getAssetInfos()[i], expected);
            }
        }
    }

    /// @dev The point of the whole design: change a collateral, redeploy nothing.
    function test_updateListWithoutRedeployingComet() public {
        CometConfiguration.AssetConfig[] memory configs = _configs(2);
        AssetListRegistry registry = _registry(configs);
        CometHarnessExtendedAssetList comet = _comet(address(registry));

        address cometBefore = address(comet);
        address moduleListBefore = MockLiquidationModule(comet.liquidationModule()).assetList();
        address pointerBefore = registry.assetsPointer();

        // Same two assets with a lowered borrow CF on index 1, plus a newly listed third asset.
        CometConfiguration.AssetConfig[] memory updated = new CometConfiguration.AssetConfig[](3);
        updated[0] = configs[0];
        updated[1] = configs[1];
        updated[1].borrowCollateralFactor = 0.10e18;
        updated[1].supplyCap = 42 * uint128(10 ** configs[1].decimals);
        updated[2] = _configs(1)[0];

        vm.prank(governor);
        registry.setAssetList(updated);

        assertEq(address(comet), cometBefore, "comet not redeployed");
        assertEq(comet.assetList(), address(registry), "registry address unchanged");
        assertEq(MockLiquidationModule(comet.liquidationModule()).assetList(), moduleListBefore, "module still bound");
        assertTrue(registry.assetsPointer() != pointerBefore, "new data contract");

        assertEq(comet.numAssets(), 3, "comet sees the appended asset");
        assertEq(comet.getAssetInfo(1).borrowCollateralFactor, 0.10e18, "comet sees the new factor");
        assertEq(comet.getAssetInfo(1).supplyCap, 42 * uint128(10 ** configs[1].decimals), "comet sees the new cap");
        assertEq(comet.getAssetInfo(2).asset, updated[2].asset, "comet sees the new asset");
        assertEq(comet.getAssetInfoByAddress(updated[2].asset).offset, 2, "byAddress finds the new asset");
    }

    function test_RevertIf_ListShrinks() public {
        CometConfiguration.AssetConfig[] memory configs = _configs(3);
        AssetListRegistry registry = _registry(configs);

        CometConfiguration.AssetConfig[] memory shorter = new CometConfiguration.AssetConfig[](2);
        shorter[0] = configs[0];
        shorter[1] = configs[1];

        vm.prank(governor);
        vm.expectRevert(IAssetListRegistryErrors.AssetListShrunk.selector);
        registry.setAssetList(shorter);
    }

    function test_RevertIf_IndexReused() public {
        CometConfiguration.AssetConfig[] memory configs = _configs(3);
        AssetListRegistry registry = _registry(configs);

        // Swapping two existing entries would rebind every borrower's assetsIn bits.
        CometConfiguration.AssetConfig[] memory reordered = new CometConfiguration.AssetConfig[](3);
        reordered[0] = configs[1];
        reordered[1] = configs[0];
        reordered[2] = configs[2];

        vm.prank(governor);
        vm.expectRevert(abi.encodeWithSelector(IAssetListRegistryErrors.AssetIndexReused.selector, uint8(0)));
        registry.setAssetList(reordered);
    }

    function test_RevertIf_NotGovernor() public {
        CometConfiguration.AssetConfig[] memory configs = _configs(2);
        AssetListRegistry registry = _registry(configs);

        vm.expectRevert();
        registry.setAssetList(configs);
    }

    function test_RevertIf_AssetNotListed() public {
        CometHarnessExtendedAssetList comet = _comet(address(_registry(_configs(3))));
        vm.expectRevert();
        comet.getAssetInfoByAddress(address(0xdead));
        vm.expectRevert();
        comet.getAssetInfo(3);
    }

    function test_RevertIf_EmptyListLookup() public {
        CometHarnessExtendedAssetList comet = _comet(address(_registry(_configs(0))));
        assertEq(comet.numAssets(), 0, "numAssets");
        vm.expectRevert();
        comet.getAssetInfoByAddress(address(0xdead));
    }

    function test_baseTokenConfigStaysOnAssetList() public {
        CometHarnessExtendedAssetList comet = _comet(address(_registry(_configs(2))));

        assertEq(comet.decimals(), 6, "base decimals");
        assertEq(comet.baseScale(), 1e6, "base scale");
        assertEq(comet.getPrice(comet.baseTokenPriceFeed()), 1e8, "base price");
        assertEq(comet.getPrice(comet.getAssetInfo(1).priceFeed), 2e8, "collateral price");
        assertEq(IERC20Metadata(comet.baseToken()).decimals(), 6, "base token");
    }

    function test_dataContractIsNotExecutable() public {
        AssetListRegistry registry = _registry(_configs(4));
        address pointer = registry.assetsPointer();
        assertEq(pointer.code.length, 1 + 4 * 64, "blob length");
        assertEq(pointer.code[0], bytes1(0x00), "leading STOP byte");
    }

    function test_getMarketInfoMatchesIndividualGetters() public {
        AssetListRegistry registry = _registry(_configs(5));
        IAssetListRegistry.MarketInfo memory market = registry.getMarketInfo();

        assertEq(market.assetsPointer, registry.assetsPointer(), "pointer");
        assertEq(market.numAssets, registry.numAssets(), "numAssets");
        assertEq(market.baseScale, registry.baseScale(), "baseScale");
        (, int256 answer, , , ) = SimplePriceFeed(registry.baseTokenPriceFeed()).latestRoundData();
        assertEq(market.basePrice, uint256(answer), "basePrice");
    }

    /// @dev getMarketInfo reads the base feed, so a broken feed takes it down with it. Callers that do
    ///      not need the base price must use the individual getters.
    function test_RevertIf_BaseFeedBrokenInMarketInfo() public {
        AssetListRegistry registry = _registry(_configs(2));
        SimplePriceFeed(registry.baseTokenPriceFeed()).setRoundData(1, 0, 0, 0, 1);

        vm.expectRevert();
        registry.getMarketInfo();

        // the list itself is still readable
        assertEq(registry.numAssets(), 2, "list unaffected");
    }

    /// @dev asset 0 active, asset 1 soft de-listed (no borrowing power, still liquidatable),
    ///      asset 2 fully de-listed.
    function _mixedConfigs() internal returns (CometConfiguration.AssetConfig[] memory configs) {
        configs = _configs(3);
        configs[1].borrowCollateralFactor = 0;
        configs[2].borrowCollateralFactor = 0;
        configs[2].liquidateCollateralFactor = 0;
    }

    /// @dev The whole point of the mode: a soft de-listed asset keeps counting toward the liquidation
    ///      threshold while it winds down, even though it has no borrowing power left.
    function test_assetPricesGatedByMode() public {
        CometConfiguration.AssetConfig[] memory configs = _mixedConfigs();
        AssetListRegistry registry = _registry(configs);
        DecoderHarness decoder = new DecoderHarness();
        address pointer = registry.assetsPointer();

        assertEq(decoder.readAsset(pointer, 0, ICometData.PriceMode.Borrow).price, 1e8, "active priced for borrow");
        assertEq(decoder.readAsset(pointer, 1, ICometData.PriceMode.Borrow).price, 0, "soft de-listed has no borrowing power");
        assertEq(decoder.readAsset(pointer, 2, ICometData.PriceMode.Borrow).price, 0, "de-listed skipped");

        assertEq(decoder.readAsset(pointer, 0, ICometData.PriceMode.Liquidation).price, 1e8, "active priced for liquidation");
        assertEq(decoder.readAsset(pointer, 1, ICometData.PriceMode.Liquidation).price, 2e8, "soft de-listed still counts for liquidation");
        assertEq(decoder.readAsset(pointer, 2, ICometData.PriceMode.Liquidation).price, 0, "de-listed skipped");
    }

    /// @dev A plain read must not pay for an oracle call; callers that do not need a price get zero.
    function test_plainReadLeavesPriceZero() public {
        AssetListRegistry registry = _registry(_configs(3));
        DecoderHarness decoder = new DecoderHarness();

        ICometData.AssetInfo memory asset = decoder.readAsset(registry.assetsPointer(), 1);
        assertEq(asset.price, 0, "not priced");
        assertTrue(asset.priceFeed != address(0), "feed still reported");
    }

    /// @dev A dead oracle on an asset nobody counts must not be able to paralyse solvency checks.
    function test_brokenFeedOnSkippedAssetDoesNotBlock() public {
        CometConfiguration.AssetConfig[] memory configs = _mixedConfigs();
        AssetListRegistry registry = _registry(configs);
        DecoderHarness decoder = new DecoderHarness();
        SimplePriceFeed(configs[2].priceFeed).setRoundData(1, 0, 0, 0, 1);

        address pointer = registry.assetsPointer();
        assertEq(decoder.readAsset(pointer, 2, ICometData.PriceMode.Borrow).price, 0, "skipped before the oracle is touched");
        assertEq(decoder.readAsset(pointer, 0, ICometData.PriceMode.Borrow).price, 1e8, "unaffected");
    }

    /// @dev ...but a dead oracle on an asset that does count must revert, not price at zero. Zero would
    ///      silently drop the collateral from the sum and make the borrower liquidatable.
    function test_RevertIf_BrokenFeedOnCountedAsset() public {
        CometConfiguration.AssetConfig[] memory configs = _mixedConfigs();
        AssetListRegistry registry = _registry(configs);
        DecoderHarness decoder = new DecoderHarness();
        SimplePriceFeed(configs[0].priceFeed).setRoundData(1, 0, 0, 0, 1);

        address pointer = registry.assetsPointer();
        vm.expectRevert();
        decoder.readAsset(pointer, 0, ICometData.PriceMode.Borrow);
    }

    /// @notice Not an assertion of a specific number, just prints the comparison for the write-up.
    function test_gasComparison() public {
        CometConfiguration.AssetConfig[] memory configs = _configs(24);
        AssetList legacy = new AssetList(configs);
        AssetListRegistry registry = _registry(configs);
        CometHarnessExtendedAssetList comet = _comet(address(registry));

        emit log_named_uint("legacy   : runtime code size", address(legacy).code.length);
        emit log_named_uint("registry : data contract size", registry.assetsPointer().code.length);

        legacy.getAssetInfo(0);
        comet.getAssetInfo(0);

        uint256 g = gasleft();
        for (uint8 i; i < 24; ++i) legacy.getAssetInfo(i);
        emit log_named_uint("legacy   : 24x getAssetInfo (old byAddress worst case)", g - gasleft());

        g = gasleft();
        comet.getAssetInfo(23);
        emit log_named_uint("comet    : 1x getAssetInfo", g - gasleft());

        g = gasleft();
        comet.getAssetInfoByAddress(configs[23].asset);
        emit log_named_uint("comet    : getAssetInfoByAddress (last)", g - gasleft());

        address feed = registry.baseTokenPriceFeed();
        registry.getMarketInfo();

        g = gasleft();
        registry.assetsPointer();
        registry.numAssets();
        registry.baseScale();
        SimplePriceFeed(registry.baseTokenPriceFeed()).latestRoundData();
        emit log_named_uint("registry : 4 separate reads", g - gasleft());

        g = gasleft();
        registry.getMarketInfo();
        emit log_named_uint("registry : 1x getMarketInfo", g - gasleft());
        feed;

        // A realistic solvency check: 24 listed collaterals, the account holds 3 of them.
        address borrower = makeAddr("borrower");
        comet.setTotalsBasic(ICometData.TotalsBasic({
            baseSupplyIndex: 1e15,
            baseBorrowIndex: 1e15,
            trackingSupplyIndex: 0,
            trackingBorrowIndex: 0,
            totalSupplyBase: 0,
            totalBorrowBase: 0,
            lastAccrualTime: uint40(block.timestamp),
            pauseFlags: 0
        }));
        for (uint8 i; i < 3; ++i) {
            comet.setCollateralBalance(borrower, configs[i].asset, uint128(10 ** configs[i].decimals));
        }
        comet.setBasePrincipal(borrower, -1e6);
        comet.isBorrowCollateralized(borrower);

        g = gasleft();
        comet.isBorrowCollateralized(borrower);
        emit log_named_uint("comet    : isBorrowCollateralized (3 of 24 held)", g - gasleft());

        CometConfiguration.AssetConfig[] memory updated = _configs(24);
        for (uint8 i; i < 24; ++i) updated[i] = configs[i];
        updated[0].supplyCap = 1;
        g = gasleft();
        vm.prank(governor);
        registry.setAssetList(updated);
        emit log_named_uint("registry : setAssetList (24 assets)", g - gasleft());
    }
}

contract SeizureCalcHarness is SeizureCalculations {
    constructor(address registry) {
        assetList = IAssetListRegistry(registry);
    }

    function readAsset(uint8 i) external view returns (ICometData.AssetInfo memory) {
        return _readAsset(_assetsPointer(), i);
    }
}

contract CoreModuleHarness is CoreLiquidationModule {
    constructor(address multisig, address[] memory executors, address[] memory pausers)
        CoreLiquidationModule(multisig, executors, pausers) {}
}

/// @notice The liquidation module reads the same registry as Comet and derives numAssets from it,
///         so a collateral appended through the registry is not invisible to liquidations.
contract LiquidationModuleAssetListTest is Test {
    address governor = makeAddr("governor");

    function _configs(uint8 n) internal returns (CometConfiguration.AssetConfig[] memory configs) {
        configs = new CometConfiguration.AssetConfig[](n);
        for (uint8 i; i < n; ++i) {
            uint8 decimals_ = uint8(6 + (i % 13));
            configs[i] = CometConfiguration.AssetConfig({
                asset: address(new FaucetToken(0, "TOKEN", decimals_, "TKN")),
                priceFeed: address(new SimplePriceFeed(int256(1e8) * int256(uint256(i + 1)), 8)),
                decimals: decimals_,
                borrowCollateralFactor: 0.70e18 + uint64(i) * 0.001e18,
                liquidateCollateralFactor: 0.80e18 + uint64(i) * 0.001e18,
                liquidationFactor: 0.90e18 + uint64(i) * 0.001e18,
                supplyCap: uint128(1_000_000 + i) * uint128(10 ** decimals_)
            });
        }
    }

    function _registry(CometConfiguration.AssetConfig[] memory configs) internal returns (AssetListRegistry) {
        return new AssetListRegistry(
            governor,
            address(new FaucetToken(0, "BASE", 6, "BASE")),
            address(new SimplePriceFeed(1e8, 8)),
            configs
        );
    }

    function test_moduleSeesAppendedCollateral() public {
        CometConfiguration.AssetConfig[] memory configs = _configs(2);
        AssetListRegistry registry = _registry(configs);
        SeizureCalcHarness module = new SeizureCalcHarness(address(registry));

        assertEq(module.numAssets(), 2, "numAssets before");

        CometConfiguration.AssetConfig[] memory updated = new CometConfiguration.AssetConfig[](3);
        updated[0] = configs[0];
        updated[1] = configs[1];
        updated[1].liquidationFactor = 0.95e18;
        updated[2] = _configs(1)[0];

        vm.prank(governor);
        registry.setAssetList(updated);

        assertEq(module.numAssets(), 3, "module sees the appended asset without being touched");
        assertEq(module.readAsset(1).liquidationFactor, 0.95e18, "module sees the new factor");
        assertEq(module.readAsset(2).asset, updated[2].asset, "module decodes the new asset");
    }

    function _harness() internal returns (CoreModuleHarness) {
        address[] memory executors = new address[](1);
        executors[0] = makeAddr("executor");
        address[] memory pausers = new address[](1);
        pausers[0] = makeAddr("pauser");
        return new CoreModuleHarness(makeAddr("multisig"), executors, pausers);
    }

    /// @dev Redeploying a Comet implementation re-runs setAssetList with the same registry; that must
    ///     not revert, or the market can never get a new implementation.
    function test_rebindingSameRegistryIsNoOp() public {
        AssetListRegistry registry = _registry(_configs(2));
        CoreModuleHarness module = _harness();
        address base = registry.baseToken();

        module.setAssetList(address(registry), 2, base);
        module.setAssetList(address(registry), 2, base);

        assertEq(address(module.assetList()), address(registry), "still bound to the registry");
    }

    function test_RevertIf_RebindingDifferentRegistry() public {
        AssetListRegistry registry = _registry(_configs(2));
        AssetListRegistry other = _registry(_configs(2));
        CoreModuleHarness module = _harness();
        address base = registry.baseToken();

        module.setAssetList(address(registry), 2, base);

        address otherBase = other.baseToken();
        vm.expectRevert();
        module.setAssetList(address(other), 2, otherBase);
    }
}
